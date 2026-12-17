import CryptoKit
import Foundation
import Yams

enum SupervisorAppsError: LocalizedError {
    case invalidRepository
    case repositoryNotFound
    case repositoryUnavailable
    case invalidRepositoryData

    var errorDescription: String? {
        switch self {
        case .invalidRepository: "The app repository URL is invalid."
        case .repositoryNotFound: "The app repository was not found."
        case .repositoryUnavailable: "The app repository could not be refreshed."
        case .invalidRepositoryData: "The app repository contains invalid metadata."
        }
    }
}

actor SupervisorAppsEndpoint {
    private struct Repository: Codable, Sendable {
        let slug: String
        let name: String
        let source: String
        let url: String
        let maintainer: String

        var json: [String: Any] {
            ["slug": slug, "name": name, "source": source, "url": url, "maintainer": maintainer]
        }
    }

    private struct RepositoryState: Codable {
        let version: Int
        var repositories: [Repository]
    }

    private static let officialRepository = Repository(
        slug: "core", name: "Home Assistant Apps", source: "https://github.com/home-assistant/apps",
        url: "https://github.com/home-assistant/apps", maintainer: "Home Assistant"
    )

    private struct App {
        let slug: String
        let repository: String
        let config: [String: Any]
        let root: URL

        var storeModel: [String: Any] {
            let architectures = config["arch"] as? [String] ?? []
            let version = config["version"] as? String
            return [
                "name": config["name"] as? String ?? slug,
                "slug": slug,
                "description": config["description"] as? String ?? "",
                "advanced": false,
                "arch": architectures,
                "available": architectures.contains("aarch64"),
                "build": config["image"] == nil,
                "documentation": file("DOCS.md") != nil,
                "homeassistant": config["homeassistant"] ?? NSNull(),
                "icon": file("icon.png") != nil,
                "logo": file("logo.png") != nil,
                "installed": false,
                "repository": repository,
                "stage": config["stage"] as? String ?? "stable",
                "update_available": false,
                "url": config["url"] ?? NSNull(),
                "version": NSNull(),
                "version_latest": version ?? ""
            ]
        }

        var details: [String: Any] {
            var value = storeModel
            value["apparmor"] = config["apparmor"] as? String ?? "default"
            for key in ["auth_api", "docker_api", "full_access", "hassio_api", "homeassistant_api",
                        "host_network", "host_pid", "ingress"] {
                value[key] = config[key] as? Bool ?? false
            }
            value["detached"] = false
            value["hassio_role"] = config["hassio_role"] ?? NSNull()
            value["long_description"] = file("README.md").flatMap {
                (try? SupervisorAppsEndpoint.readFile($0, limit: 1_048_576))
                    .flatMap { String(data: $0, encoding: .utf8) }
            } ?? NSNull()
            value["rating"] = config["rating"] ?? NSNull()
            value["signed"] = false
            return value
        }

        var uninstalledDetails: [String: Any] {
            var value = details
            let hostname = slug.replacingOccurrences(of: "_", with: "-")
            value["state"] = "unknown"
            value["hostname"] = hostname
            value["dns"] = [hostname]
            value["options"] = config["options"] as? [String: Any] ?? [:]
            value["schema"] = NSNull()
            value["changelog"] = file("CHANGELOG.md") != nil
            value["system_managed"] = false
            value["system_managed_config_entry"] = NSNull()
            return value
        }

        func file(_ name: String) -> URL? {
            let url = root.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return url
        }
    }

    private let directory: URL
    private let stateFile: URL
    private let repositoryDirectory: URL
    private let runGit: @Sendable ([String]) async throws -> Void

    init(directory: URL, runGit: @escaping @Sendable ([String]) async throws -> Void = SupervisorAppsEndpoint.runGit) throws {
        self.directory = directory
        self.runGit = runGit
        stateFile = directory.appendingPathComponent("repositories.json")
        repositoryDirectory = directory.appendingPathComponent("repositories", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: repositoryDirectory,
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard let url = URLComponents(string: request.target), url.scheme == nil, url.host == nil,
              url.percentEncodedPath == url.path, url.query == nil else {
            return .error(400, "Invalid app request")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        do {
            if parts == ["addons"] {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                return try json(["result": "ok", "data": ["addons": [String]()] as [String: Any]])
            }
            if parts.count == 3, parts[0] == "addons",
               ["info", "icon", "logo", "documentation", "changelog"].contains(parts[2]) {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                guard let app = try await loadApps().first(where: { $0.slug == parts[1] }) else {
                    return .error(404, "App not found")
                }
                if parts[2] == "info" {
                    return try json(["result": "ok", "data": app.uninstalledDetails])
                }
                return appResource(parts[2], app: app)
            }
            guard !parts.isEmpty, parts[0] == "store" else { return .error(404, "App operation is not available") }
            if parts == ["store"] {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                let apps = try await loadApps()
                return try json(["result": "ok", "data": [
                    "addons": apps.map(\.storeModel),
                    "repositories": try repositories().map(\.json)
                ]])
            }
            if parts == ["store", "reload"] {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                guard validEmptyPost(request) else { return .error(400, "Invalid app request") }
                try await refreshRepositories()
                return try json(["result": "ok", "data": [:] as [String: Any]])
            }
            if parts == ["store", "addons"] {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                return try json(["result": "ok", "data": ["addons": try await loadApps().map(\.storeModel)]])
            }
            if parts.count >= 3, parts[1] == "addons" {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                let apps = try await loadApps()
                guard let app = apps.first(where: { $0.slug == parts[2] }) else {
                    return .error(404, "App not found")
                }
                if parts.count == 3 ||
                    (parts.count == 4 &&
                     !["availability", "changelog", "documentation", "icon", "logo"].contains(parts[3])) {
                    return try json(["result": "ok", "data": app.details])
                }
                if parts.count == 4, ["availability", "changelog", "documentation"].contains(parts[3]) {
                    switch parts[3] {
                    case "availability":
                        guard app.storeModel["available"] as? Bool == true else {
                            return .error(409, "App is not available for this architecture")
                        }
                        return try json(["result": "ok", "data": [:] as [String: Any]])
                    default:
                        return appResource(parts[3], app: app)
                    }
                }
                if parts.count == 4, ["icon", "logo"].contains(parts[3]) {
                    return appResource(parts[3], app: app)
                }
            }
            if parts == ["store", "repositories"] {
                switch request.method {
                case "GET":
                    guard validRead(request) else { return .error(400, "Invalid repository request") }
                    return try json(["result": "ok", "data": try repositories().map(\.json)])
                case "POST":
                    guard validPost(request),
                          let value = try? JSONDecoder().decode(AddRepository.self, from: request.body) else {
                        return .error(400, "Invalid repository request")
                    }
                    let repository = try await addRepository(value.repository)
                    return try json(["result": "ok", "data": repository.json])
                default:
                    return .error(405, "Method not allowed")
                }
            }
            if parts.count == 3, parts[1] == "repositories" {
                switch request.method {
                case "GET":
                    guard validRead(request) else { return .error(400, "Invalid repository request") }
                    guard let repository = try repositories().first(where: { $0.slug == parts[2] }) else {
                        return .error(404, "Repository not found")
                    }
                    return try json(["result": "ok", "data": repository.json])
                case "DELETE":
                    guard validDelete(request) else { return .error(400, "Invalid repository request") }
                    try removeRepository(parts[2])
                    return try json(["result": "ok", "data": [:] as [String: Any]])
                default:
                    return .error(405, "Method not allowed")
                }
            }
            return .error(503, "App operation is not available")
        } catch let error as SupervisorAppsError {
            if case .invalidRepository = error {
                return .error(400, error.localizedDescription)
            }
            if case .repositoryNotFound = error {
                return .error(404, error.localizedDescription)
            }
            return .error(500, error.localizedDescription)
        } catch {
            NSLog("macha: unable to read app repository data: %@", error.localizedDescription)
            return .error(500, "Unable to read app repository data")
        }
    }

    private struct AddRepository: Decodable {
        let repository: String
    }

    private func repositories() throws -> [Repository] {
        guard FileManager.default.fileExists(atPath: stateFile.path) else {
            return [Self.officialRepository]
        }
        let data = try Data(contentsOf: stateFile)
        guard let state = try? JSONDecoder().decode(RepositoryState.self, from: data), state.version == 1 else {
            throw SupervisorAppsError.invalidRepositoryData
        }
        return state.repositories
    }

    private func addRepository(_ source: String) async throws -> Repository {
        let parsed = try Self.parseRepositorySource(source)
        let slug = Self.repositorySlug(source)
        guard slug != "core" else { throw SupervisorAppsError.invalidRepository }
        var current = try repositories()
        guard !current.contains(where: { $0.slug == slug }) else {
            throw SupervisorAppsError.invalidRepository
        }
        let url = repositoryURL(slug)
        try await clone(parsed, to: url)
        let repository = try Self.readRepository(directory: url, slug: slug, source: source)
        current.append(repository)
        try save(current)
        return repository
    }

    private func refreshRepositories() async throws {
        var current = try repositories()
        for index in current.indices {
            let repository = current[index]
            let path = repositoryURL(repository.slug)
            if FileManager.default.fileExists(atPath: path.appendingPathComponent(".git").path) {
                try await pull(path)
            } else {
                try await clone(Self.parseRepositorySource(repository.source), to: path)
            }
            current[index] = try Self.readRepository(directory: path, slug: repository.slug, source: repository.source)
        }
        try save(current)
    }

    private func removeRepository(_ slug: String) throws {
        guard slug != "core", Self.validRepositorySlug(slug) else {
            throw SupervisorAppsError.invalidRepository
        }
        var current = try repositories()
        guard current.contains(where: { $0.slug == slug }) else {
            throw SupervisorAppsError.repositoryNotFound
        }
        current.removeAll { $0.slug == slug }
        let path = repositoryURL(slug)
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
        try save(current)
    }

    private func loadApps() async throws -> [App] {
        try await ensureRepositoriesPresent()
        var result: [App] = []
        for repository in try repositories() {
            let root = repositoryURL(repository.slug)
            for configFile in try Self.appConfigurationFiles(in: root) {
                guard let config = try Self.readMapping(configFile),
                      let appName = config["slug"] as? String,
                      Self.validSlug(appName) else {
                    throw SupervisorAppsError.invalidRepositoryData
                }

                let slug = "\(repository.slug)_\(appName)"
                result.append(App(slug: slug, repository: repository.slug, config: config,
                                  root: configFile.deletingLastPathComponent()))
            }
        }
        return result.sorted { $0.slug < $1.slug }
    }

    func definition(for slug: String) async throws -> SupervisorAppDefinition {
        guard let app = try await loadApps().first(where: { $0.slug == slug }) else {
            throw SupervisorAppRegistryError.notFound
        }
        return try SupervisorAppDefinition(slug: app.slug, configuration: app.config)
    }

    func selfInfo(for record: SupervisorAppRecord) async -> SupervisorHTTPResponse {
        do {
            guard let app = try await loadApps().first(where: { $0.slug == record.slug }),
                  let options = try JSONSerialization.jsonObject(with: record.options) as? [String: Any] else {
                return .error(404, "App not found")
            }
            var details = app.uninstalledDetails
            details["installed"] = true
            details["state"] = "started"
            details["version"] = record.version
            details["options"] = options
            return try json(["result": "ok", "data": details])
        } catch {
            NSLog("macha: unable to load app information: %@", error.localizedDescription)
            return .error(500, "Unable to load app information")
        }
    }

    private func save(_ repositories: [Repository]) throws {
        let data = try JSONEncoder().encode(RepositoryState(version: 1, repositories: repositories))
        try data.write(to: stateFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateFile.path)
    }

    private func repositoryURL(_ slug: String) -> URL {
        repositoryDirectory.appendingPathComponent(slug, isDirectory: true)
    }

    private func ensureRepositoriesPresent() async throws {
        var current = try repositories()
        var changed = false
        for index in current.indices {
            let repository = current[index]
            let path = repositoryURL(repository.slug)
            if !FileManager.default.fileExists(atPath: path.appendingPathComponent(".git").path) {
                try await clone(Self.parseRepositorySource(repository.source), to: path)
                current[index] = try Self.readRepository(directory: path, slug: repository.slug, source: repository.source)
                changed = true
            }
        }
        if changed { try save(current) }
    }

    private func clone(_ source: (url: String, branch: String?), to destination: URL) async throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        var arguments = ["clone", "--quiet", "--depth=1"]
        if let branch = source.branch { arguments += ["--branch", branch] }
        arguments += ["--", source.url, destination.path]
        try await runGit(arguments)
    }

    private func pull(_ repository: URL) async throws {
        try await runGit(["-C", repository.path, "pull", "--ff-only", "--quiet"])
    }

    private static func runGit(_ arguments: [String]) async throws {
        let success = await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
            environment["GIT_TERMINAL_PROMPT"] = "0"
            environment["GIT_CONFIG_NOSYSTEM"] = "1"
            environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus == 0
            } catch {
                return false
            }
        }.value
        guard success else { throw SupervisorAppsError.repositoryUnavailable }
    }

    private static func parseRepositorySource(_ source: String) throws -> (url: String, branch: String?) {
        let parts = source.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let rawURL = String(parts[0])
        let branch = parts.count == 2 ? String(parts[1]) : nil
        guard !rawURL.isEmpty, branch?.isEmpty != true,
              let components = URLComponents(string: rawURL),
              ["https", "ssh"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty,
              components.user == nil || components.scheme?.lowercased() == "ssh",
              components.password == nil, components.query == nil, components.fragment == nil else {
            throw SupervisorAppsError.invalidRepository
        }
        return (rawURL, branch)
    }

    private static func repositorySlug(_ source: String) -> String {
        let hash = Insecure.SHA1.hash(data: Data(source.utf8))
        return hash.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static func readRepository(directory: URL, slug: String, source: String) throws -> Repository {
        let metadataURL = ["repository.yaml", "repository.yml", "repository.json"]
            .map { directory.appendingPathComponent($0) }
            .first { regularFile($0) }
        guard let metadataURL else {
            if slug == officialRepository.slug, source == officialRepository.source {
                return officialRepository
            }
            throw SupervisorAppsError.invalidRepositoryData
        }
        guard let metadata = try readMapping(metadataURL),
              let name = metadata["name"] as? String, !name.isEmpty else {
            throw SupervisorAppsError.invalidRepositoryData
        }
        return Repository(slug: slug, name: name, source: source,
                          url: metadata["url"] as? String ?? source,
                          maintainer: metadata["maintainer"] as? String ?? "")
    }

    private static func appConfigurationFiles(in repository: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: repository, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { throw SupervisorAppsError.invalidRepositoryData }
        var result: [URL] = []
        for case let file as URL in enumerator {
            let name = file.lastPathComponent
            if name == "rootfs" {
                enumerator.skipDescendants()
                continue
            }
            let values = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if ["config.yaml", "config.yml", "config.json"].contains(name), values.isDirectory != true {
                result.append(file)
            }
        }
        return result
    }

    static func readMapping(_ url: URL) throws -> [String: Any]? {
        guard let data = try? readFile(url, limit: 1_048_576),
              let text = String(data: data, encoding: .utf8) else {
            throw SupervisorAppsError.invalidRepositoryData
        }
        let value: Any
        if url.pathExtension.lowercased() == "json" {
            value = try JSONSerialization.jsonObject(with: data)
        } else {
            value = try Yams.load(yaml: text) ?? [:]
        }
        return value as? [String: Any]
    }

    private func textFile(_ url: URL, missing: String) -> SupervisorHTTPResponse {
        guard let data = try? Self.readFile(url, limit: 1_048_576),
              let value = String(data: data, encoding: .utf8) else {
            return SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(missing.utf8))
        }
        return SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(value.utf8))
    }

    private func appResource(_ resource: String, app: App) -> SupervisorHTTPResponse {
        switch resource {
        case "icon", "logo":
            guard let image = app.file(resource + ".png"),
                  let data = try? Self.readFile(image, limit: 10 * 1024 * 1024) else {
                return .error(404, "App image not found")
            }
            return SupervisorHTTPResponse(status: 200, contentType: "image/png", body: data)
        case "documentation":
            return textFile(app.root.appendingPathComponent("DOCS.md"), missing: "No documentation available.")
        case "changelog":
            return textFile(app.root.appendingPathComponent("CHANGELOG.md"), missing: "No changelog available.")
        default:
            return .error(404, "App resource not found")
        }
    }

    private func json(_ value: [String: Any]) throws -> SupervisorHTTPResponse {
        SupervisorHTTPResponse(status: 200, contentType: "application/json",
                               body: try JSONSerialization.data(withJSONObject: value))
    }

    private func validRead(_ request: SupervisorHTTPRequest) -> Bool {
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        return request.method == "GET" && request.range == nil &&
            (request.body.isEmpty || emptyObject) && request.upload == nil
    }

    private func validEmptyPost(_ request: SupervisorHTTPRequest) -> Bool {
        request.method == "POST" && request.range == nil && request.upload == nil &&
            (request.body.isEmpty || (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true)
    }

    private func validPost(_ request: SupervisorHTTPRequest) -> Bool {
        request.method == "POST" && request.range == nil && request.upload == nil
    }

    private static func validSlug(_ slug: String) -> Bool {
        !slug.isEmpty && slug.utf8.count <= 64 &&
            slug.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46 }
    }

    private static func validRepositorySlug(_ slug: String) -> Bool {
        slug.utf8.count == 8 &&
            slug.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func regularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private static func readFile(_ url: URL, limit: Int) throws -> Data {
        guard regularFile(url),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue, size <= limit else {
            throw SupervisorAppsError.invalidRepositoryData
        }
        return try Data(contentsOf: url)
    }

    private func validDelete(_ request: SupervisorHTTPRequest) -> Bool {
        request.method == "DELETE" && request.range == nil && request.body.isEmpty && request.upload == nil
    }
}
