import CryptoKit
import Foundation
import Yams

extension SupervisorAppsEndpoint {
    func reconcileRepositories(_ sources: [String]) async throws {
        let existing = try repositories()
        var desired = [Self.officialRepository]
        for source in sources {
            _ = try Self.parseRepositorySource(source)
            let slug = Self.repositorySlug(source)
            guard !desired.contains(where: { $0.slug == slug }) else {
                throw SupervisorAppsError.invalidRepository
            }
            if let repository = existing.first(where: { $0.slug == slug && $0.source == source }) {
                desired.append(repository)
            } else {
                guard !existing.contains(where: { $0.slug == slug }) else {
                    throw SupervisorAppsError.invalidRepository
                }
                let path = repositoryURL(slug)
                try await clone(Self.parseRepositorySource(source), to: path)
                desired.append(try Self.readRepository(directory: path, slug: slug, source: source))
            }
        }
        for repository in existing where !desired.contains(where: { $0.slug == repository.slug }) {
            let path = repositoryURL(repository.slug)
            if FileManager.default.fileExists(atPath: path.path) {
                try FileManager.default.removeItem(at: path)
            }
        }
        try save(desired)
    }

    func repositories() throws -> [Repository] {
        guard FileManager.default.fileExists(atPath: stateFile.path) else {
            return [Self.officialRepository]
        }
        let data = try Data(contentsOf: stateFile)
        guard let state = try? PropertyListDecoder().decode(RepositoryState.self, from: data), state.version == 1 else {
            throw SupervisorAppsError.invalidRepositoryData
        }
        return state.repositories
    }

    func addRepository(_ source: String) async throws -> Repository {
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

    func refreshUpdates() async throws {
        try await refreshRepositories()
        await runAutoUpdates()
    }

    func refreshRepositories() async throws {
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

    func runAutoUpdates() async {
        guard let runtime, let appJobs else { return }
        let installed: [SupervisorAppRecord]
        let apps: [App]
        do {
            installed = try await runtime.registry.all()
            apps = try readLocalApps()
        } catch {
            report("Unable to check apps for auto-update: \(error.localizedDescription)")
            return
        }
        let appsBySlug = Dictionary(uniqueKeysWithValues: apps.map { ($0.slug, $0) })
        let notifyPanel = self.notifyPanel
        for record in installed where record.autoUpdate {
            guard let app = appsBySlug[record.slug],
                let latest = app.config["version"] as? String,
                latest != record.version
            else { continue }
            do {
                let definition = try SupervisorAppDefinition(slug: app.slug, configuration: app.config)
                let (_, task) = try await appJobs.start(.appUpdate, slug: record.slug) {
                    try await runtime.update(definition)
                    if let previous = record.ingress, previous.panel {
                        let updated = try await runtime.registry.get(record.slug)?.ingress
                        if updated != previous {
                            guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                            try await notifyPanel(record.slug, false)
                            if updated?.panel == true { try await notifyPanel(record.slug, true) }
                        }
                    }
                }
                _ = try await task.value
            } catch {
                report("App \(record.slug) auto-update failed: \(error.localizedDescription)")
            }
        }
    }

    func repairRepository(_ slug: String) async throws {
        guard slug == "core" || Self.validRepositorySlug(slug) else {
            throw SupervisorAppsError.invalidRepository
        }
        var current = try repositories()
        guard let index = current.firstIndex(where: { $0.slug == slug }) else {
            throw SupervisorAppsError.repositoryNotFound
        }
        let repository = current[index]
        let path = repositoryURL(repository.slug)
        try await clone(Self.parseRepositorySource(repository.source), to: path)
        current[index] = try Self.readRepository(directory: path, slug: repository.slug, source: repository.source)
        try save(current)
    }

    func removeRepository(_ slug: String) async throws {
        guard slug != "core", Self.validRepositorySlug(slug) else {
            throw SupervisorAppsError.invalidRepository
        }
        var current = try repositories()
        guard current.contains(where: { $0.slug == slug }) else {
            throw SupervisorAppsError.repositoryNotFound
        }
        if let runtime {
            let installed = try await runtime.registry.all()
            if installed.contains(where: { $0.slug.hasPrefix("\(slug)_") }) {
                throw SupervisorAppsError.repositoryInUse
            }
        }
        current.removeAll { $0.slug == slug }
        let path = repositoryURL(slug)
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
        try save(current)
    }

    func loadApps() async throws -> [App] {
        try await ensureRepositoriesPresent()
        return try readLocalApps()
    }

    func readLocalApps() throws -> [App] {
        var result: [App] = []
        for repository in try repositories() {
            let root = repositoryURL(repository.slug)
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            let configFiles: [URL]
            do {
                configFiles = try Self.appConfigurationFiles(in: root)
            } catch {
                UnifiedLogging.supervisor.warning(
                    "skipping app repository \(repository.slug, privacy: .public) due to error: \(error.localizedDescription, privacy: .public)"
                )
                continue
            }
            for configFile in configFiles {
                do {
                    guard let config = try Self.readMapping(configFile),
                        let appName = config["slug"] as? String,
                        Self.validSlug(appName)
                    else {
                        UnifiedLogging.supervisor.warning(
                            "skipping invalid app configuration at \(configFile.path, privacy: .public)")
                        continue
                    }

                    let slug = "\(repository.slug)_\(appName)"
                    result.append(
                        App(
                            slug: slug, repository: repository.slug, config: config,
                            root: configFile.deletingLastPathComponent()))
                } catch {
                    UnifiedLogging.supervisor.warning(
                        "skipping unreadable app configuration at \(configFile.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                    continue
                }
            }
        }
        return result.sorted { $0.slug < $1.slug }
    }

    private func save(_ repositories: [Repository]) throws {
        let data = try PropertyListEncoder().encode(RepositoryState(version: 1, repositories: repositories))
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
                do {
                    try await clone(Self.parseRepositorySource(repository.source), to: path)
                    current[index] = try Self.readRepository(
                        directory: path, slug: repository.slug, source: repository.source)
                    changed = true
                } catch {
                    UnifiedLogging.supervisor.error(
                        "unable to initialize app repository \(repository.slug, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                }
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

    static func runGit(_ arguments: [String]) async throws {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        let result: SubprocessResult
        do {
            result = try await SubprocessRunner.run(
                executable: "/usr/bin/git",
                arguments: arguments,
                environment: environment,
                standardOutput: .discard,
                standardError: .discard
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SupervisorAppsError.repositoryUnavailable
        }
        guard result.exitCode == 0 else { throw SupervisorAppsError.repositoryUnavailable }
    }

    static func parseRepositorySource(_ source: String) throws -> (url: String, branch: String?) {
        let parts = source.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let rawURL = String(parts[0])
        let branch = parts.count == 2 ? String(parts[1]) : nil
        guard !rawURL.isEmpty, branch?.isEmpty != true,
            let components = URLComponents(string: rawURL),
            ["https", "ssh"].contains(components.scheme?.lowercased() ?? ""),
            let host = components.host, !host.isEmpty,
            components.user == nil || components.scheme?.lowercased() == "ssh",
            components.password == nil, components.query == nil, components.fragment == nil
        else {
            throw SupervisorAppsError.invalidRepository
        }
        return (rawURL, branch)
    }

    static func repositorySlug(_ source: String) -> String {
        let hash = Insecure.SHA1.hash(data: Data(source.lowercased().utf8))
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
            let name = metadata["name"] as? String, !name.isEmpty
        else {
            throw SupervisorAppsError.invalidRepositoryData
        }
        return Repository(
            slug: slug, name: name, source: source,
            url: metadata["url"] as? String ?? source,
            maintainer: metadata["maintainer"] as? String ?? "")
    }

    private static func appConfigurationFiles(in repository: URL) throws -> [URL] {
        guard
            let enumerator = FileManager.default.enumerator(
                at: repository, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        else { throw SupervisorAppsError.invalidRepositoryData }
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
            let text = String(data: data, encoding: .utf8)
        else {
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

}
