import CryptoKit
import CoreFoundation
import Foundation
import os
import Yams

enum SupervisorAppsError: LocalizedError {
    case invalidRepository
    case repositoryNotFound
    case repositoryInUse
    case repositoryUnavailable
    case invalidRepositoryData

    var errorDescription: String? {
        switch self {
        case .invalidRepository: "The app repository URL is invalid."
        case .repositoryNotFound: "The app repository was not found."
        case .repositoryInUse: "The app repository is in use by installed apps."
        case .repositoryUnavailable: "The app repository could not be refreshed."
        case .invalidRepositoryData: "The app repository contains invalid metadata."
        }
    }
}

actor SupervisorAppsEndpoint {
    struct Summary: Sendable {
        struct Addon: Sendable {
            let name: String
            let slug: String
            let version: String
            let versionLatest: String
            let updateAvailable: Bool
            let state: String
            let repository: String
            let icon: Bool

            var json: [String: Any] {
                [
                    "name": name,
                    "slug": slug,
                    "version": version,
                    "version_latest": versionLatest,
                    "update_available": updateAvailable,
                    "state": state,
                    "repository": repository,
                    "icon": icon
                ]
            }
        }

        struct Repository: Sendable {
            let name: String
            let slug: String

            var json: [String: Any] {
                ["name": name, "slug": slug]
            }
        }

        let addons: [Addon]
        let repositories: [Repository]
    }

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

        var isArchitectureAvailable: Bool {
            (config["arch"] as? [String] ?? []).contains("aarch64")
        }

        var isMachineAvailable: Bool {
            SupervisorAppDefinition.isMachineCompatible(in: config)
        }

        var storeModel: [String: Any] {
            let architectures = config["arch"] as? [String] ?? []
            let version = config["version"] as? String
            return [
                "name": config["name"] as? String ?? slug,
                "slug": slug,
                "description": config["description"] as? String ?? "",
                "advanced": false,
                "arch": architectures,
                "available": isArchitectureAvailable && isMachineAvailable,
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

        private func configBool(_ key: String) -> Bool? {
            guard let value = config[key] else { return nil }
            if let number = value as? NSNumber {
                guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
                return number.boolValue
            }
            return value as? Bool
        }

        var apparmor: String {
            if let enabled = configBool("apparmor") {
                if !enabled { return "disable" }
                return file("apparmor.txt") != nil ? "profile" : "default"
            }
            if let text = config["apparmor"] as? String {
                return text
            }
            return file("apparmor.txt") != nil ? "profile" : "default"
        }

        var details: [String: Any] {
            var value = storeModel
            let apparmor = self.apparmor
            let authAPI = configBool("auth_api") ?? false
            let dockerAPI = configBool("docker_api") ?? false
            let fullAccess = configBool("full_access") ?? false
            let hassioAPI = configBool("hassio_api") ?? false
            let homeAssistantAPI = configBool("homeassistant_api") ?? false
            let hostNetwork = configBool("host_network") ?? false
            let hostPID = configBool("host_pid") ?? false
            let hostUTS = configBool("host_uts") ?? false
            let ingress = configBool("ingress") ?? false
            let kernelModules = configBool("kernel_modules") ?? false
            let hassioRole = config["hassio_role"] as? String ?? "default"
            let privileged = config["privileged"] as? [String] ?? []
            let ports = config["ports"] as? [String: Any] ?? [:]
            let hasExposedPorts = ports.values.contains { !($0 is NSNull) }
            let signed = false

            value["apparmor"] = apparmor
            value["auth_api"] = authAPI
            value["docker_api"] = dockerAPI
            value["full_access"] = fullAccess
            value["hassio_api"] = hassioAPI
            value["homeassistant_api"] = homeAssistantAPI
            value["host_network"] = hostNetwork
            value["host_pid"] = hostPID
            value["ingress"] = ingress
            value["detached"] = false
            value["hassio_role"] = hassioRole
            value["long_description"] = file("README.md").flatMap {
                (try? SupervisorAppsEndpoint.readFile($0, limit: 1_048_576))
                    .flatMap { String(data: $0, encoding: .utf8) }
            } ?? NSNull()
            value["rating"] = SupervisorAppsEndpoint.securityRating(
                apparmor: apparmor,
                ingress: ingress,
                hostNetwork: hostNetwork,
                hasExposedPorts: hasExposedPorts,
                authAPI: authAPI,
                signed: signed,
                privileged: privileged,
                kernelModules: kernelModules,
                hassioRole: hassioRole,
                hostPID: hostPID,
                hostUTS: hostUTS,
                dockerAPI: dockerAPI,
                fullAccess: fullAccess
            )
            value["signed"] = signed
            return value
        }

        var uninstalledDetails: [String: Any] {
            var value = details
            let hostname = slug.replacingOccurrences(of: "_", with: "-")
            value["state"] = "unknown"
            value["hostname"] = hostname
            value["dns"] = [hostname]
            value["options"] = config["options"] as? [String: Any] ?? [:]
            if let schema = config["schema"] as? [String: Any] {
                value["schema"] = SupervisorAppOptions.uiSchema(schema) ?? NSNull() as Any
            } else {
                value["schema"] = NSNull()
            }
            value["changelog"] = file("CHANGELOG.md") != nil
            value["translations"] = translations
            value["boot_config"] = (config["boot"] as? String) ?? SupervisorAppBootConfig.auto.rawValue
            value["machine"] = config["machine"] as? [String] ?? []
            value["system_managed"] = false
            value["system_managed_config_entry"] = NSNull()
            return value
        }

        var translations: [String: Any] {
            let folder = root.appendingPathComponent("translations", isDirectory: true)
            guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let entries = try? FileManager.default.contentsOfDirectory(
                      at: folder,
                      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                      options: [.skipsHiddenFiles]
                  ) else {
                return [:]
            }
            var result: [String: Any] = [:]
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let ext = entry.pathExtension.lowercased()
                guard ["yaml", "yml", "json"].contains(ext),
                      let itemValues = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      itemValues.isRegularFile == true, itemValues.isSymbolicLink != true else {
                    continue
                }
                let language = entry.deletingPathExtension().lastPathComponent
                guard !language.isEmpty, language.utf8.count <= 32,
                      language.utf8.allSatisfy({
                          (48...57).contains($0) || (65...90).contains($0) ||
                              (97...122).contains($0) || $0 == 95 || $0 == 45
                      }),
                      let mapping = try? SupervisorAppsEndpoint.readMapping(entry),
                      JSONSerialization.isValidJSONObject(mapping) else {
                    continue
                }
                result[language] = mapping
            }
            return result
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
    private let bootID: String
    private var report: @Sendable (String) -> Void = { _ in }
    private var runtime: SupervisorAppRuntime?
    private var appJobs: SupervisorAppJobs?
    private var appLogs: SupervisorAppLogs?
    private var ingress: SupervisorIngress?
    private var sharedDirectory: URL?
    private var isPwnedEnabled: (@Sendable () async -> Bool)?
    private var pendingRestartAppSlugs: (@Sendable () async -> Set<String>)?
    private var pwnedLookup: SupervisorPwnedCheck.RangeLookup = SupervisorPwnedCheck.fetchHIBPRange
    private var notifyPanel: (@Sendable (String, Bool) async throws -> Void)?
    private let preUpdateBackup = OSAllocatedUnfairLock<(@Sendable (String, String) async throws -> Void)?>(initialState: nil)

    nonisolated func setPreUpdateBackup(_ handler: @escaping @Sendable (String, String) async throws -> Void) {
        preUpdateBackup.withLock { $0 = handler }
    }

    struct BackupSnapshot: Sendable {
        let descriptors: [SupervisorAppBackup.Descriptor]
        let repositories: [String]
    }

    func appRegistry() -> SupervisorAppRegistry? {
        runtime?.registry
    }

    func backupSnapshot(
        requestedSlugs: [String]?,
        includeAllInstalled: Bool,
        directory: URL
    ) async throws -> BackupSnapshot {
        guard let runtime else {
            if let requestedSlugs, !requestedSlugs.isEmpty {
                throw SupervisorAppRegistryError.notFound
            }
            return BackupSnapshot(descriptors: [], repositories: [])
        }
        let installed = try await runtime.registry.all()
        let bySlug = Dictionary(uniqueKeysWithValues: installed.map { ($0.slug, $0) })
        let selected: [SupervisorAppRecord]
        if includeAllInstalled {
            selected = installed.sorted { $0.slug < $1.slug }
        } else {
            var records: [SupervisorAppRecord] = []
            for slug in requestedSlugs ?? [] {
                guard let record = bySlug[slug] else {
                    throw SupervisorAppRegistryError.notFound
                }
                records.append(record)
            }
            selected = records
        }
        let catalog = (try? await loadApps()) ?? []
        let catalogBySlug = Dictionary(uniqueKeysWithValues: catalog.map { ($0.slug, $0) })
        let appsDir = directory.appendingPathComponent("apps", isDirectory: true)
        let appConfigsDir = directory.appendingPathComponent("app_configs", isDirectory: true)
        var descriptors: [SupervisorAppBackup.Descriptor] = []
        for record in selected {
            let name = (catalogBySlug[record.slug]?.config["name"] as? String) ?? record.slug
            descriptors.append(try SupervisorAppBackup.Descriptor.from(
                record: record, name: name, appsDirectory: appsDir, appConfigsDirectory: appConfigsDir
            ))
        }
        let customRepos = (try? repositories().filter { $0.slug != Self.officialRepository.slug }.map(\.source)) ?? []
        return BackupSnapshot(descriptors: descriptors, repositories: customRepos)
    }

    func stopAppsForBackup(_ slugs: [String]) async throws -> [String] {
        guard let runtime, !slugs.isEmpty else { return [] }
        var stopped: [String] = []
        for slug in slugs {
            guard let record = try await runtime.registry.get(slug),
                  record.state == .running || record.state == .starting else { continue }
            try await runtime.stop(slug)
            stopped.append(slug)
        }
        return stopped
    }

    func restartAppsAfterBackup(_ slugs: [String]) async {
        guard let runtime, !slugs.isEmpty else { return }
        for slug in slugs {
            do {
                try await runtime.start(slug)
            } catch {
                UnifiedLogging.supervisor.error("unable to restart app \(slug, privacy: .public) after backup/restore: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    init(directory: URL,
         bootID: String = SupervisorHostEndpoint.currentBootID(),
         runGit: @escaping @Sendable ([String]) async throws -> Void = SupervisorAppsEndpoint.runGit) throws {
        self.directory = directory
        self.bootID = bootID
        self.runGit = runGit
        stateFile = directory.appendingPathComponent("repositories.plist")
        repositoryDirectory = directory.appendingPathComponent("repositories", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: repositoryDirectory,
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    func attach(runtime: SupervisorAppRuntime, jobs: SupervisorAppJobs, logs: SupervisorAppLogs,
                ingress: SupervisorIngress? = nil,
                sharedDirectory: URL? = nil,
                isPwnedEnabled: (@Sendable () async -> Bool)? = nil,
                pendingRestartAppSlugs: (@Sendable () async -> Set<String>)? = nil,
                pwnedLookup: @escaping SupervisorPwnedCheck.RangeLookup = SupervisorPwnedCheck.fetchHIBPRange,
                notifyPanel: (@Sendable (String, Bool) async throws -> Void)? = nil,
                report: @escaping @Sendable (String) -> Void = { _ in }) {
        self.runtime = runtime
        self.appJobs = jobs
        self.appLogs = logs
        self.ingress = ingress
        self.sharedDirectory = sharedDirectory
        self.isPwnedEnabled = isPwnedEnabled
        self.pendingRestartAppSlugs = pendingRestartAppSlugs
        self.pwnedLookup = pwnedLookup
        self.notifyPanel = notifyPanel
        self.report = report
    }

    func detach() {
        runtime = nil
        appJobs = nil
        appLogs = nil
        ingress = nil
        sharedDirectory = nil
        isPwnedEnabled = nil
        pendingRestartAppSlugs = nil
        pwnedLookup = SupervisorPwnedCheck.fetchHIBPRange
        notifyPanel = nil
        preUpdateBackup.withLock { $0 = nil }
        report = { _ in }
    }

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

    func retryJobNotifications() async throws {
        try await appJobs?.retryNotifications()
    }

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) async -> SupervisorHTTPResponse {
        guard let url = URLComponents(string: request.target), url.scheme == nil, url.host == nil,
              url.percentEncodedPath == url.path else {
            return .error(400, "Invalid app request")
        }
        let prefix = version == .v2 ? "apps" : "addons"
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let isDirectAppLog = (parts.count == 3 || parts.count == 4) &&
            parts[0] == prefix && parts[2] == "logs" &&
            (parts.count == 3 || ["latest", "follow"].contains(parts[3]))
        let isBootAppLog = (parts.count == 5 || parts.count == 6) &&
            parts[0] == prefix && parts[2] == "logs" && parts[3] == "boots" &&
            (parts.count == 5 || ["latest", "follow"].contains(parts[5]))
        let isAppLog = isDirectAppLog || isBootAppLog
        guard url.query == nil || isAppLog else { return .error(400, "Invalid app request") }
        do {
            if parts == [prefix, "reload"] {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                guard validEmptyPost(request) else { return .error(400, "Invalid app request") }
                try await refreshRepositories()
                await runAutoUpdates()
                return try json(["result": "ok", "data": [:] as [String: Any]])
            }
            if version == .v2, parts == ["apps", "status"] {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                guard let runtime else {
                    return try json(["result": "ok", "data": ["apps": [[String: Any]]()] as [String: Any]])
                }
                let installed = try await runtime.registry.all()
                let catalog = try await loadApps()
                let statuses = installed.map { record in
                    Self.statusModel(record, app: catalog.first { $0.slug == record.slug })
                }
                return try json(["result": "ok", "data": ["apps": statuses]])
            }
            if version == .v2, parts.count == 3, parts[0] == "apps", parts[2] == "status" {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request), SupervisorAppRecord.validSlug(parts[1]) else {
                    return .error(400, "Invalid app request")
                }
                guard let record = try await runtime?.registry.get(parts[1]) else {
                    return .error(404, "App not found")
                }
                let app = try await loadApps().first(where: { $0.slug == record.slug })
                return try json(["result": "ok", "data": Self.statusModel(record, app: app)])
            }
            if parts.count == 4, parts[0] == prefix, parts[2] == "options", parts[3] == "validate" {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                return try await validateOptions(request, slug: parts[1])
            }
            if parts.count == 3, parts[0] == prefix, parts[2] == "security" {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                return try await updateSecurity(request, slug: parts[1])
            }
            if parts.count == 3, parts[0] == prefix, parts[2] == "sys_options" {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                return try await updateSystemOptions(request, slug: parts[1])
            }
            if parts.count == 3, parts[0] == prefix, parts[2] == "stdin" {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                return try await writeStdin(request, slug: parts[1])
            }
            if parts.count == 3, parts[0] == prefix, parts[2] == "stats" {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request), SupervisorAppRecord.validSlug(parts[1]) else {
                    return .error(400, "Invalid app request")
                }
                guard let runtime else { return .error(503, "App runtime is unavailable") }
                let stats = try await runtime.stats(parts[1])
                return try json(["result": "ok", "data": stats.json(version: version)])
            }
            let allowedAppActions = version == .v2
                ? ["rebuild", "uninstall", "start", "stop", "restart", "options"]
                : ["install", "update", "rebuild", "uninstall", "start", "stop", "restart", "options"]
            if request.method == "POST", parts.count == 3, parts[0] == prefix,
               allowedAppActions.contains(parts[2]) {
                return await operation(parts[2], slug: parts[1], request: request)
            }
            if request.method == "POST", parts.count == 4, parts[0] == "store", parts[1] == prefix,
               ["install", "update"].contains(parts[3]) {
                return await operation(parts[3], slug: parts[2], request: request)
            }
            if request.method == "POST", parts.count == 5, parts[0] == "store", parts[1] == prefix,
               ["install", "update"].contains(parts[3]) {
                return await operation(parts[3], slug: parts[2], requestedVersion: parts[4], request: request)
            }
            if parts == [prefix] {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                guard let runtime else {
                    return try json(["result": "ok", "data": [prefix: [String]()] as [String: Any]])
                }
                let installed = try await runtime.registry.all()
                let catalog = try await loadApps()
                let models = installed.map { record in
                    Self.installedModel(record, app: catalog.first { $0.slug == record.slug }, version: version)
                }
                return try json(["result": "ok", "data": [prefix: models]])
            }
            if isAppLog {
                let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
                guard request.method == "GET", request.upload == nil,
                      request.body.isEmpty || emptyObject else {
                    return .error(400, "Invalid app log request")
                }
                guard SupervisorAppRecord.validSlug(parts[1]), let runtime, let appLogs,
                      try await runtime.registry.get(parts[1]) != nil else {
                    return .error(404, "App not found")
                }
                let store = try await appLogs.store(for: parts[1])
                if isBootAppLog {
                    let boot = parts[4]
                    guard boot == "0" || boot == bootID else {
                        return .error(400, "Boot ID not found")
                    }
                    return SupervisorLogEndpoint(log: store).response(
                        to: request, logPath: "/\(prefix)/\(parts[1])/logs/boots/\(boot)", defaultLines: nil
                    )
                }
                return SupervisorLogEndpoint(log: store).response(
                    to: request, logPath: "/\(prefix)/\(parts[1])/logs", defaultLines: nil
                )
            }
            if parts.count == 3, parts[0] == prefix,
               ["info", "icon", "logo", "documentation", "changelog"].contains(parts[2]) {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                let slug = parts[1]
                let record = try await runtime?.registry.get(slug)
                let app = try await loadApps().first(where: { $0.slug == slug })
                if parts[2] == "info" {
                    let details: [String: Any]
                    if let record {
                        details = try await installedDetails(record, app: app, version: version)
                    } else if version == .v1, let app {
                        details = app.uninstalledDetails
                    } else {
                        return .error(404, "App not found")
                    }
                    return try json(["result": "ok", "data": details])
                }
                guard record != nil || (version == .v1 && app != nil) else {
                    return .error(404, "App not found")
                }
                return appResource(parts[2], app: app)
            }
            guard !parts.isEmpty, parts[0] == "store" else { return .error(404, "App operation is not available") }
            if parts == ["store"] {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                let apps = try await loadApps()
                let records = try await runtime?.registry.all() ?? []
                return try json(["result": "ok", "data": [
                    prefix: apps.map { app in
                        Self.storeModel(app, record: records.first { $0.slug == app.slug }, version: version)
                    },
                    "repositories": try repositories().map(\.json)
                ]])
            }
            if parts == ["store", "reload"] {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                guard validEmptyPost(request) else { return .error(400, "Invalid app request") }
                try await refreshRepositories()
                await runAutoUpdates()
                return try json(["result": "ok", "data": [:] as [String: Any]])
            }
            if parts == ["store", prefix] {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                let apps = try await loadApps()
                let records = try await runtime?.registry.all() ?? []
                return try json(["result": "ok", "data": [prefix: apps.map { app in
                    Self.storeModel(app, record: records.first { $0.slug == app.slug }, version: version)
                }]])
            }
            if parts.count >= 3, parts[1] == prefix {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                let apps = try await loadApps()
                guard let app = apps.first(where: { $0.slug == parts[2] }) else {
                    return .error(404, "App not found")
                }
                if parts.count == 3 ||
                    (parts.count == 4 &&
                     !["availability", "changelog", "documentation", "icon", "logo"].contains(parts[3])) {
                    let record = try await runtime?.registry.get(app.slug)
                    var details = app.details
                    for (key, value) in Self.storeModel(app, record: record, version: version) { details[key] = value }
                    if version == .v2 { details.removeValue(forKey: "advanced") }
                    return try json(["result": "ok", "data": details])
                }
                if parts.count == 4, ["availability", "changelog", "documentation"].contains(parts[3]) {
                    switch parts[3] {
                    case "availability":
                        guard app.isArchitectureAvailable else {
                            return .error(409, "App is not available for this architecture")
                        }
                        guard app.isMachineAvailable else {
                            return .error(409, "App is not available for this machine")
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
                    _ = try await addRepository(value.repository)
                    return try json(["result": "ok", "data": [:] as [String: Any]])
                default:
                    return .error(405, "Method not allowed")
                }
            }
            if parts.count == 4, parts[1] == "repositories", parts[3] == "repair" {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                guard validEmptyPost(request) else { return .error(400, "Invalid repository request") }
                try await repairRepository(parts[2])
                return try json(["result": "ok", "data": [:] as [String: Any]])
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
                    try await removeRepository(parts[2])
                    return try json(["result": "ok", "data": [:] as [String: Any]])
                default:
                    return .error(405, "Method not allowed")
                }
            }
            return .error(503, "App operation is not available")
        } catch SupervisorAppRegistryError.notFound {
            return .error(404, "App not found")
        } catch SupervisorAppRegistryError.invalidTransition {
            return .error(409, "App cannot change state")
        } catch SupervisorAppRuntimeError.unavailable {
            return .error(503, "App runtime is unavailable")
        } catch SupervisorAppRuntimeError.busy {
            return .error(409, "App is already changing state")
        } catch let error as SupervisorAppLogsError {
            return .error(409, error.localizedDescription)
        } catch let error as SupervisorAppsError {
            if case .invalidRepository = error {
                return .error(400, error.localizedDescription)
            }
            if case .repositoryInUse = error {
                return .error(400, error.localizedDescription)
            }
            if case .repositoryNotFound = error {
                return .error(404, error.localizedDescription)
            }
            return .error(500, error.localizedDescription)
        } catch {
            UnifiedLogging.supervisor.error("unable to read app repository data: \(error.localizedDescription, privacy: .public)")
            return .error(500, "Unable to read app repository data")
        }
    }

    private struct AddRepository: Decodable {
        let repository: String
    }

    private static let sensitivePrivileges: Set<String> = [
        "BPF", "CHECKPOINT_RESTORE", "DAC_READ_SEARCH", "NET_ADMIN", "NET_RAW",
        "PERFMON", "SYS_ADMIN", "SYS_MODULE", "SYS_PTRACE", "SYS_RAWIO"
    ]

    static func securityRating(
        apparmor: String = "default",
        ingress: Bool = false,
        hostNetwork: Bool = false,
        hasExposedPorts: Bool = false,
        authAPI: Bool = false,
        signed: Bool = false,
        privileged: [String] = [],
        kernelModules: Bool = false,
        hassioRole: String = "default",
        hostPID: Bool = false,
        hostUTS: Bool = false,
        dockerAPI: Bool = false,
        fullAccess: Bool = false
    ) -> Int {
        var rating = 5

        if apparmor == "disable" {
            rating -= 1
        } else if apparmor == "profile" {
            rating += 1
        }

        if ingress {
            rating += 2
        } else if !hostNetwork && !hasExposedPorts {
            rating += 2
        } else if authAPI {
            rating += 1
        }

        if signed {
            rating += 1
        }

        if kernelModules || privileged.contains(where: { sensitivePrivileges.contains($0) }) {
            rating -= 1
        }

        if hassioRole == "manager" {
            rating -= 1
        } else if hassioRole == "admin" {
            rating -= 2
        }

        if hostNetwork {
            rating -= 1
        }

        if hostPID {
            rating -= 2
        }

        if hostUTS && privileged.contains("SYS_ADMIN") {
            rating -= 1
        }

        if dockerAPI || fullAccess {
            rating = 1
        }

        return min(max(rating, 1), 8)
    }

    private static func state(_ record: SupervisorAppRecord) -> String {
        switch record.state {
        case .running: "started"
        case .starting: "startup"
        case .stopping: "stopping"
        case .stopped: "stopped"
        case .interrupted: "error"
        }
    }

    private static func storeModel(_ app: App, record: SupervisorAppRecord?,
                                   version: SupervisorAPIVersion = .v1) -> [String: Any] {
        var value = app.storeModel
        if let record {
            value["installed"] = true
            value["version"] = record.version
            value["update_available"] = (app.config["version"] as? String).map { $0 != record.version } ?? false
        }
        if version == .v2 {
            value.removeValue(forKey: "advanced")
        }
        return value
    }

    private static func statusModel(_ record: SupervisorAppRecord, app: App?) -> [String: Any] {
        let versionLatest = (app?.config["version"] as? String) ?? record.version
        let updateAvailable = (app?.config["version"] as? String).map { $0 != record.version } ?? false
        return [
            "slug": record.slug,
            "state": state(record),
            "operation": NSNull(),
            "name": (app?.config["name"] as? String) ?? record.slug,
            "version": record.version,
            "version_latest": versionLatest,
            "update_available": updateAvailable,
            "boot": record.boot.rawValue,
            "watchdog": record.watchdog,
            "ingress_panel": record.ingress?.panel ?? false,
            "protected": record.protected,
            "auto_update": record.autoUpdate
        ]
    }

    private static func installedModel(_ record: SupervisorAppRecord, app: App?,
                                       version: SupervisorAPIVersion = .v1) -> [String: Any] {
        var value = app.map { storeModel($0, record: record, version: version) } ?? [
            "slug": record.slug, "name": record.slug, "description": "",
            "version": record.version, "version_latest": record.version,
            "installed": true, "update_available": false, "available": false,
            "repository": "", "stage": "stable", "detached": true,
            "icon": false, "logo": false
        ]
        value["state"] = state(record)
        value["detached"] = app == nil
        return value
    }

    private func installedDetails(_ record: SupervisorAppRecord, app: App?,
                                  version: SupervisorAPIVersion = .v1) async throws -> [String: Any] {
        var value: [String: Any]
        if let app {
            value = app.uninstalledDetails
            for (key, item) in Self.storeModel(app, record: record, version: version) { value[key] = item }
            value["detached"] = false
        } else {
            let hostname = record.slug.replacingOccurrences(of: "_", with: "-")
            value = Self.installedModel(record, app: nil, version: version)
            if version == .v1 { value["advanced"] = false }
            value["arch"] = [String]()
            value["build"] = record.image.hasPrefix("local/")
            value["documentation"] = false
            value["homeassistant"] = NSNull()
            value["url"] = NSNull()
            value["apparmor"] = "default"
            value["auth_api"] = record.usesAuthAPI
            value["docker_api"] = false
            value["full_access"] = false
            value["hassio_api"] = record.supervisorAPI
            value["homeassistant_api"] = record.homeAssistantAPI
            value["host_network"] = false
            value["host_pid"] = false
            value["ingress"] = record.ingress != nil
            let role = record.supervisorRole?.rawValue ?? "default"
            value["hassio_role"] = role
            value["long_description"] = NSNull()
            value["rating"] = Self.securityRating(
                ingress: record.ingress != nil,
                hasExposedPorts: !record.ports.isEmpty,
                authAPI: record.usesAuthAPI,
                hassioRole: role
            )
            value["signed"] = false
            value["hostname"] = hostname
            value["dns"] = [hostname]
            value["schema"] = NSNull()
            value["changelog"] = false
            value["system_managed"] = false
            value["system_managed_config_entry"] = NSNull()
        }
        if version == .v2 {
            value.removeValue(forKey: "advanced")
        }
        value["state"] = Self.state(record)
        value["boot"] = record.boot.rawValue
        value["boot_config"] = record.bootConfig.rawValue
        value["auto_update"] = record.autoUpdate
        value["watchdog"] = record.watchdog
        value["protected"] = record.protected
        value["system_managed"] = record.systemManaged
        value["system_managed_config_entry"] = record.systemManagedConfigEntry ?? NSNull()
        value["machine"] = app?.config["machine"] as? [String] ?? []
        value["network_description"] = app?.config["ports_description"] as? [String: String] ?? [:]
        for key in ["host_ipc", "host_uts", "host_dbus", "gpio", "usb",
                    "kernel_modules", "devicetree", "udev", "video"] {
            value[key] = app?.config[key] as? Bool ?? false
        }
        value["audio"] = (app?.config["audio"] as? Bool) ?? record.usesAudio
        value["uart"] = (app?.config["uart"] as? Bool) ?? record.usesUART
        value["stdin"] = record.stdin
        value["tmpfs"] = record.tmpfs
        value["journald"] = record.journald
        for key in ["privileged", "devices"] {
            value[key] = app?.config[key] as? [String] ?? []
        }
        value["services"] = record.declaredServices.map(\.declaration)
        value["discovery"] = record.declaredDiscovery
        value["translations"] = app?.translations ?? [:] as [String: Any]
        value["ingress_entry"] = NSNull()
        value["ingress_url"] = NSNull()
        value["ingress_port"] = NSNull()
        value["ingress_panel"] = record.ingress?.panel ?? false
        if let ingressInfo = record.ingress, let ingress,
           let endpoints = try? await ingress.endpoints(for: record) {
            value["ingress_entry"] = endpoints.entry
            value["ingress_url"] = endpoints.url
            value["ingress_port"] = ingressInfo.port
        }
        value["audio_input"] = record.audioInput ?? NSNull()
        value["audio_output"] = record.audioOutput ?? NSNull()
        if let runtime, let address = try? await runtime.address(record.slug) {
            value["ip_address"] = address
        } else {
            value["ip_address"] = "0.0.0.0"
        }
        value["log_format"] = "plain"
        value["startup"] = app?.config["startup"] as? String ?? "application"
        value["webui"] = app?.config["webui"] as? String ?? NSNull() as Any
        value["operation"] = NSNull()
        guard let options = try JSONSerialization.jsonObject(with: record.options) as? [String: Any] else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        value["options"] = options
        if let storedSchema = record.optionsSchema {
            guard let schema = try JSONSerialization.jsonObject(with: storedSchema) as? [String: Any] else {
                throw SupervisorAppRegistryError.invalidRecord
            }
            value["schema"] = SupervisorAppOptions.uiSchema(schema) ?? NSNull() as Any
        }
        var network: [String: Any] = [:]
        if let declaredPorts = app?.config["ports"] as? [String: Any] {
            for key in declaredPorts.keys {
                network[key] = NSNull()
            }
        }
        for port in record.ports {
            guard network[port.key] == nil || network[port.key] is NSNull else {
                throw SupervisorAppRegistryError.invalidRecord
            }
            network[port.key] = port.host
        }
        value["network"] = network
        return value
    }

    private func operation(_ action: String, slug: String, requestedVersion: String? = nil,
                           request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard let runtime, let appJobs else { return .error(503, "App operation is not available") }
        guard SupervisorAppRecord.validSlug(slug), request.range == nil, request.upload == nil else {
            return .error(400, "Invalid app request")
        }
        let body: [String: Any]
        if request.body.isEmpty {
            body = [:]
        } else if let parsed = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
            body = parsed
        } else {
            return .error(400, "Invalid app request")
        }
        do {
            let existing = try await runtime.registry.get(slug)
            let kind: SupervisorJob.Kind
            let background: Bool
            let work: SupervisorAppJobs.Operation
            switch action {
            case "install", "update":
                guard Set(body.keys).isSubset(of: action == "update" ? ["background", "backup"] : ["background"]),
                      let requestedBackground = Self.requestBoolean("background", in: body),
                      let backup = Self.requestBoolean("backup", in: body) else {
                    return .error(400, "Unsupported app operation options")
                }
                guard action == "install" ? existing == nil : existing != nil else {
                    return .error(409, action == "install" ? "App is already installed" : "App is not installed")
                }
                let definition = try await definition(for: slug)
                if let requestedVersion, requestedVersion != definition.version {
                    return .error(404, "App version \(requestedVersion) not found")
                }
                if action == "update", existing?.version == definition.version {
                    return .error(409, "No app update is available")
                }
                if action == "update", let existing, let encodedSchema = definition.optionsSchema {
                    guard let options = try JSONSerialization.jsonObject(with: existing.options) as? [String: Any],
                          let schema = try JSONSerialization.jsonObject(with: encodedSchema) as? [String: Any] else {
                        throw SupervisorAppRegistryError.invalidRecord
                    }
                    try SupervisorAppOptions.validate(options, schema: schema)
                }
                kind = action == "install" ? .appInstall : .appUpdate
                background = requestedBackground
                let notifyPanel = self.notifyPanel
                if action == "update", existing?.ingress?.panel == true, notifyPanel == nil {
                    return .error(503, "Panel synchronization is unavailable")
                }
                let backupHandler = preUpdateBackup.withLock { $0 }
                if action == "update", backup, backupHandler == nil {
                    return .error(503, "Backup service is unavailable")
                }
                let previousVersion = existing?.version ?? ""
                work = {
                    if action == "install" { try await runtime.prepare(definition) }
                    else {
                        if backup, let backupHandler {
                            try await backupHandler(slug, previousVersion)
                        }
                        try await runtime.update(definition)
                        if let previous = existing?.ingress, previous.panel {
                            let updated = try await runtime.registry.get(slug)?.ingress
                            if updated != previous {
                                guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                                try await notifyPanel(slug, false)
                                if updated?.panel == true { try await notifyPanel(slug, true) }
                            }
                        }
                    }
                }
            case "rebuild":
                guard let existing else { return .error(404, "App not found") }
                guard Set(body.keys).isSubset(of: ["background", "force"]),
                      let requestedBackground = Self.requestBoolean("background", in: body),
                      Self.requestBoolean("force", in: body) != nil else {
                    return .error(400, "Unsupported app operation options")
                }
                let definition = try await definition(for: slug)
                let notifyPanel = self.notifyPanel
                if existing.ingress?.panel == true, notifyPanel == nil {
                    return .error(503, "Panel synchronization is unavailable")
                }
                kind = .appRebuild
                background = requestedBackground
                work = {
                    try await runtime.rebuild(definition)
                    if let previous = existing.ingress, previous.panel {
                        let updated = try await runtime.registry.get(slug)?.ingress
                        if updated != previous {
                            guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                            try await notifyPanel(slug, false)
                            if updated?.panel == true { try await notifyPanel(slug, true) }
                        }
                    }
                }
            case "start", "stop", "restart", "uninstall":
                guard existing != nil else { return .error(404, "App not found") }
                guard Set(body.keys).isSubset(of: action == "uninstall" ? ["remove_config"] : []),
                      let removeConfig = Self.requestBoolean("remove_config", in: body) else {
                    return .error(400, "Unsupported app operation options")
                }
                background = false
                switch action {
                case "start":
                    kind = .appStart
                    work = { try await runtime.start(slug) }
                case "stop":
                    kind = .appStop
                    work = { try await runtime.stop(slug) }
                case "restart":
                    kind = .appRestart
                    work = { try await runtime.restart(slug) }
                default:
                    kind = .appRemove
                    let ingress = self.ingress
                    let notifyPanel = self.notifyPanel
                    if existing?.ingress?.panel == true, notifyPanel == nil {
                        return .error(503, "Panel synchronization is unavailable")
                    }
                    work = {
                        try await runtime.remove(slug, removeData: removeConfig)
                        await ingress?.revoke(slug)
                        if existing?.ingress?.panel == true {
                            guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                            try await notifyPanel(slug, false)
                        }
                    }
                }
            case "options":
                guard let existing else { return .error(404, "App not found") }
                guard !body.isEmpty,
                      Set(body.keys).isSubset(of: ["options", "ingress_panel", "boot", "auto_update", "watchdog", "network", "audio_input", "audio_output"]),
                      body["ingress_panel"] == nil || Self.requestBoolean("ingress_panel", in: body) != nil,
                      body["auto_update"] == nil || Self.requestBoolean("auto_update", in: body) != nil,
                      body["watchdog"] == nil || Self.requestBoolean("watchdog", in: body) != nil else {
                    return .error(400, "Unsupported app configuration")
                }
                let panel = body["ingress_panel"] == nil ? nil : Self.requestBoolean("ingress_panel", in: body)
                let autoUpdate = body["auto_update"] == nil ? nil : Self.requestBoolean("auto_update", in: body)
                let watchdog = body["watchdog"] == nil ? nil : Self.requestBoolean("watchdog", in: body)
                let audioInput: String??
                if let rawAudioInput = body["audio_input"] {
                    if rawAudioInput is NSNull {
                        audioInput = .some(nil)
                    } else if let text = rawAudioInput as? String, HostAudioDeviceInfo.isValidProfileName(text) {
                        guard existing.usesAudio else {
                            return .error(400, "App does not support audio")
                        }
                        audioInput = .some(text)
                    } else {
                        return .error(400, "Invalid app audio_input option")
                    }
                } else {
                    audioInput = nil
                }
                let audioOutput: String??
                if let rawAudioOutput = body["audio_output"] {
                    if rawAudioOutput is NSNull {
                        audioOutput = .some(nil)
                    } else if let text = rawAudioOutput as? String, HostAudioDeviceInfo.isValidProfileName(text) {
                        guard existing.usesAudio else {
                            return .error(400, "App does not support audio")
                        }
                        audioOutput = .some(text)
                    } else {
                        return .error(400, "Invalid app audio_output option")
                    }
                } else {
                    audioOutput = nil
                }
                let boot: SupervisorAppBoot?
                if let rawBoot = body["boot"] {
                    guard let text = rawBoot as? String, let parsed = SupervisorAppBoot(rawValue: text) else {
                        return .error(400, "Unsupported app configuration")
                    }
                    guard !(existing.bootConfig == .manualOnly && parsed == .auto) else {
                        return .error(400, "App boot cannot be set to auto")
                    }
                    boot = parsed
                } else {
                    boot = nil
                }
                let updatedPorts: [SupervisorAppPort]?
                if let rawNetwork = body["network"] {
                    let catalogApp = try await loadApps().first(where: { $0.slug == slug })
                    if rawNetwork is NSNull {
                        if let catalogApp {
                            updatedPorts = try SupervisorAppDefinition(slug: catalogApp.slug,
                                                                       configuration: catalogApp.config).ports
                        } else {
                            updatedPorts = []
                        }
                    } else {
                        guard let mapping = rawNetwork as? [String: Any] else {
                            return .error(400, "Unsupported app network configuration")
                        }
                        let allowedKeys: Set<String>
                        if let declared = catalogApp?.config["ports"] as? [String: Any] {
                            allowedKeys = Set(declared.keys)
                        } else {
                            allowedKeys = Set(existing.ports.map(\.key))
                        }
                        var byKey = Dictionary(uniqueKeysWithValues: existing.ports.map { ($0.key, $0) })
                        for (name, rawValue) in mapping {
                            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
                            guard parts.count == 2,
                                  let guest = UInt16(parts[0]), guest > 0,
                                  let transport = SupervisorAppPort.Transport(rawValue: String(parts[1])),
                                  allowedKeys.contains(name) else {
                                return .error(400, "Unsupported app network configuration")
                            }
                            if rawValue is NSNull {
                                byKey.removeValue(forKey: name)
                                continue
                            }
                            guard let number = rawValue as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                                  number.doubleValue.rounded(.towardZero) == number.doubleValue,
                                  let host = UInt16(exactly: number.int64Value), host > 0 else {
                                return .error(400, "Unsupported app network configuration")
                            }
                            if let ingress = existing.ingress, transport == .tcp, guest == ingress.port {
                                return .error(400, "Unsupported app network configuration")
                            }
                            byKey[name] = SupervisorAppPort(host: host, guest: guest, transport: transport)
                        }
                        let candidate = byKey.values.sorted {
                            $0.key < $1.key
                        }
                        guard candidate.count <= 64,
                              Set(candidate.map { "\($0.host)/\($0.transport.rawValue)" }).count == candidate.count else {
                            return .error(400, "Unsupported app network configuration")
                        }
                        updatedPorts = candidate
                    }
                } else {
                    updatedPorts = nil
                }
                let data: Data?
                if let raw = body["options"] {
                    if raw is NSNull {
                        let app = try await loadApps().first(where: { $0.slug == slug })
                        let defaults = app?.config["options"] as? [String: Any] ?? [:]
                        guard JSONSerialization.isValidJSONObject(defaults) else {
                            return .error(400, "Unsupported app configuration")
                        }
                        data = try JSONSerialization.data(withJSONObject: defaults, options: [.sortedKeys])
                    } else {
                        guard let options = raw as? [String: Any], JSONSerialization.isValidJSONObject(options) else {
                            return .error(400, "Unsupported app configuration")
                        }
                        let validated: [String: Any]
                        if let schema = try await optionsSchema(for: existing) {
                            validated = try SupervisorAppOptions.validate(
                                options, schema: schema, resolveSecret: secretResolver()
                            )
                        } else {
                            validated = options
                        }
                        data = try JSONSerialization.data(withJSONObject: validated, options: [.sortedKeys])
                    }
                } else {
                    data = nil
                }
                guard panel == nil || existing.ingress != nil else {
                    return .error(400, "App does not support ingress")
                }
                let notifyPanel = self.notifyPanel
                guard panel == nil || notifyPanel != nil else {
                    return .error(503, "Panel synchronization is unavailable")
                }
                kind = .appOptions
                background = false
                work = {
                    try await runtime.configure(slug, options: data, panel: panel,
                                                boot: boot, autoUpdate: autoUpdate, watchdog: watchdog,
                                                ports: updatedPorts,
                                                audioInput: audioInput, audioOutput: audioOutput)
                    if let panel {
                        guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                        try await notifyPanel(slug, panel)
                    }
                }
            default:
                return .error(404, "App operation is not available")
            }

            let (job, task) = try await appJobs.start(kind, slug: slug, operation: work)
            if background {
                return try json(["result": "ok", "data": ["job_id": job.hexID]])
            }
            _ = try await task.value
            return try json(["result": "ok", "data": [:] as [String: Any]])
        } catch SupervisorJobError.busy {
            return .error(409, "Another Supervisor operation is running")
        } catch SupervisorJobError.recoveryRequired {
            return .error(409, "An interrupted operation requires attention")
        } catch SupervisorAppRegistryError.notFound {
            return .error(404, "App not found")
        } catch SupervisorAppRegistryError.invalidTransition {
            return .error(409, "App cannot change state")
        } catch let error as SupervisorAppDefinitionError {
            report("App \(slug) \(action) rejected due to invalid or unsupported metadata.")
            return .error(400, error.localizedDescription)
        } catch let error as SupervisorAppBuildError {
            report("App \(slug) \(action) build failed: \(error.localizedDescription)")
            switch error {
            case .missingDockerfile, .invalidBuildConfig:
                return .error(400, error.localizedDescription)
            case .builderUnavailable:
                return .error(503, error.localizedDescription)
            case .buildFailed:
                return .error(500, error.localizedDescription)
            }
        } catch let error as SupervisorAppOptionsError {
            return .error(400, error.localizedDescription)
        } catch let error as SupervisorAppLogsError {
            return .error(409, error.localizedDescription)
        } catch is SupervisorPanelNotificationError {
            return .error(502, "App changed, but Home Assistant could not synchronize its sidebar panel")
        } catch SupervisorAppRuntimeError.unavailable {
            return .error(503, "App runtime is unavailable")
        } catch SupervisorAppRuntimeError.busy {
            return .error(409, "App is already changing state")
        } catch SupervisorAppRuntimeError.alreadyRunning {
            return .error(409, "App is running")
        } catch SupervisorAppRuntimeError.notRunning {
            return .error(409, "App is not running")
        } catch SupervisorAppRuntimeError.cleanup {
            return .error(500, "App cleanup failed; recovery is required")
        } catch {
            UnifiedLogging.supervisor.error("app operation failed")
            return .error(500, "App operation failed")
        }
    }

    private static func requestBoolean(_ key: String, in body: [String: Any]) -> Bool? {
        guard let value = body[key] else { return false }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private func optionsSchema(for record: SupervisorAppRecord) async throws -> [String: Any]? {
        if let storedSchema = record.optionsSchema {
            guard let schema = try JSONSerialization.jsonObject(with: storedSchema) as? [String: Any] else {
                throw SupervisorAppRegistryError.invalidRecord
            }
            return schema
        }
        guard let app = try await loadApps().first(where: { $0.slug == record.slug }),
              app.config["version"] as? String == record.version else { return nil }
        return app.config["schema"] as? [String: Any]
    }

    private func writeStdin(_ request: SupervisorHTTPRequest, slug: String) async throws -> SupervisorHTTPResponse {
        guard SupervisorAppRecord.validSlug(slug), request.range == nil, request.upload == nil else {
            return .error(400, "Invalid app request")
        }
        guard let runtime else { return .error(503, "App operation is not available") }
        var payload = request.body
        if !payload.isEmpty && payload.last != 0x0A {
            payload.append(0x0A)
        }
        do {
            try await runtime.writeStdin(payload, to: slug)
            return try json(["result": "ok", "data": [:] as [String: Any]])
        } catch SupervisorAppRegistryError.notFound {
            return .error(404, "App not found")
        } catch SupervisorAppRuntimeError.stdinDisabled {
            return .error(400, "App does not support stdin")
        } catch SupervisorAppRuntimeError.notRunning {
            return .error(409, "App is not running")
        } catch SupervisorAppRuntimeError.unavailable {
            return .error(503, "App runtime is unavailable")
        }
    }

    private func updateSecurity(_ request: SupervisorHTTPRequest, slug: String) async throws -> SupervisorHTTPResponse {
        guard SupervisorAppRecord.validSlug(slug), validPost(request),
              let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              Set(body.keys) == ["protected"],
              let protected = Self.requestBoolean("protected", in: body) else {
            return .error(400, "Invalid app security request")
        }
        guard let runtime else { return .error(503, "App runtime is unavailable") }
        try await runtime.setProtected(protected, for: slug)
        return try json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func updateSystemOptions(_ request: SupervisorHTTPRequest,
                                     slug: String) async throws -> SupervisorHTTPResponse {
        guard SupervisorAppRecord.validSlug(slug), validPost(request),
              let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              !body.isEmpty,
              Set(body.keys).isSubset(of: ["system_managed", "system_managed_config_entry"]) else {
            return .error(400, "Invalid app system options request")
        }
        guard let runtime else { return .error(503, "App runtime is unavailable") }
        guard let existing = try await runtime.registry.get(slug) else {
            return .error(404, "App not found")
        }
        let systemManaged: Bool
        if body["system_managed"] != nil {
            guard let parsed = Self.requestBoolean("system_managed", in: body) else {
                return .error(400, "Invalid app system options request")
            }
            systemManaged = parsed
        } else {
            systemManaged = existing.systemManaged
        }
        let configEntry: String?
        if let rawEntry = body["system_managed_config_entry"] {
            if rawEntry is NSNull {
                configEntry = nil
            } else if let text = rawEntry as? String, !text.isEmpty, text.utf8.count <= 256,
                      !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
                configEntry = text
            } else {
                return .error(400, "Invalid app system options request")
            }
        } else {
            configEntry = systemManaged ? existing.systemManagedConfigEntry : nil
        }
        guard systemManaged || configEntry == nil else {
            return .error(400, "system_managed_config_entry requires system_managed to be enabled")
        }
        try await runtime.setSystemOptions(systemManaged: systemManaged, configEntry: configEntry, for: slug)
        return try json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func validateOptions(_ request: SupervisorHTTPRequest, slug: String) async throws -> SupervisorHTTPResponse {
        guard SupervisorAppRecord.validSlug(slug), validPost(request) else {
            return .error(400, "Invalid app request")
        }
        guard let runtime else { return .error(503, "App runtime is unavailable") }
        guard let record = try await runtime.registry.get(slug) else { return .error(404, "App not found") }
        let submitted: [String: Any]
        if request.body.isEmpty {
            submitted = [:]
        } else if let parsed = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
            submitted = parsed
        } else {
            return .error(400, "Invalid app request")
        }
        guard let schema = try await optionsSchema(for: record) else {
            return try json(["result": "ok", "data": ["valid": true, "message": "", "pwned": false]])
        }
        let options: [String: Any]
        if submitted.isEmpty {
            guard let saved = try JSONSerialization.jsonObject(with: record.options) as? [String: Any] else {
                throw SupervisorAppRegistryError.invalidRecord
            }
            options = saved
        } else {
            options = submitted
        }
        let resolver = secretResolver()
        do {
            let validated = try SupervisorAppOptions.validate(options, schema: schema, resolveSecret: resolver)
            let pwned: Bool
            if await isPwnedEnabled?() ?? false {
                let passwords = SupervisorAppOptions.passwordValues(
                    in: validated, schema: schema, resolveSecret: resolver
                )
                pwned = await SupervisorPwnedCheck.isPwned(passwords, lookup: pwnedLookup)
            } else {
                pwned = false
            }
            return try json(["result": "ok", "data": ["valid": true, "message": "", "pwned": pwned]])
        } catch let error as SupervisorAppOptionsError {
            guard case .unsupported = error else {
                return try json(["result": "ok", "data": [
                    "valid": false, "message": error.localizedDescription, "pwned": false
                ]])
            }
            return .error(400, "The app options schema uses an unsupported type.")
        }
    }

    private func secretResolver() -> SupervisorAppOptions.SecretResolver? {
        guard let sharedDirectory else { return nil }
        let secrets = SupervisorAppOptions.loadSecrets(from: sharedDirectory)
        return { secrets[$0] }
    }

    private func repositories() throws -> [Repository] {
        guard FileManager.default.fileExists(atPath: stateFile.path) else {
            return [Self.officialRepository]
        }
        let data = try Data(contentsOf: stateFile)
        guard let state = try? PropertyListDecoder().decode(RepositoryState.self, from: data), state.version == 1 else {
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

    func refreshUpdates() async throws {
        try await refreshRepositories()
        await runAutoUpdates()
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

    private func runAutoUpdates() async {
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
                  latest != record.version else { continue }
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

    private func repairRepository(_ slug: String) async throws {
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

    private func removeRepository(_ slug: String) async throws {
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

    private func loadApps() async throws -> [App] {
        try await ensureRepositoriesPresent()
        return try readLocalApps()
    }

    private func readLocalApps() throws -> [App] {
        var result: [App] = []
        for repository in try repositories() {
            let root = repositoryURL(repository.slug)
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            let configFiles: [URL]
            do {
                configFiles = try Self.appConfigurationFiles(in: root)
            } catch {
                UnifiedLogging.supervisor.warning("skipping app repository \(repository.slug, privacy: .public) due to error: \(error.localizedDescription, privacy: .public)")
                continue
            }
            for configFile in configFiles {
                do {
                    guard let config = try Self.readMapping(configFile),
                          let appName = config["slug"] as? String,
                          Self.validSlug(appName) else {
                        UnifiedLogging.supervisor.warning("skipping invalid app configuration at \(configFile.path, privacy: .public)")
                        continue
                    }

                    let slug = "\(repository.slug)_\(appName)"
                    result.append(App(slug: slug, repository: repository.slug, config: config,
                                      root: configFile.deletingLastPathComponent()))
                } catch {
                    UnifiedLogging.supervisor.warning("skipping unreadable app configuration at \(configFile.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    continue
                }
            }
        }
        return result.sorted { $0.slug < $1.slug }
    }

    func supervisorSummary() async throws -> Summary {
        let repos = try repositories().map { Summary.Repository(name: $0.name, slug: $0.slug) }
        guard let runtime else {
            return Summary(addons: [], repositories: repos)
        }
        let records = try await runtime.registry.all()
        let appsBySlug = Dictionary(uniqueKeysWithValues: (try readLocalApps()).map { ($0.slug, $0) })
        let addons = records.map { record -> Summary.Addon in
            let app = appsBySlug[record.slug]
            let latest = (app?.config["version"] as? String) ?? record.version
            return Summary.Addon(
                name: (app?.config["name"] as? String) ?? record.slug,
                slug: record.slug,
                version: record.version,
                versionLatest: latest,
                updateAvailable: app != nil && latest != record.version,
                state: Self.state(record),
                repository: app?.repository ?? "",
                icon: app?.file("icon.png") != nil
            )
        }
        return Summary(addons: addons, repositories: repos)
    }

    func installedApps(from records: [SupervisorAppRecord], restartRequiredSlugs: Set<String> = []) -> [InstalledApp] {
        let appsBySlug: [String: App]
        do {
            appsBySlug = Dictionary(uniqueKeysWithValues: (try readLocalApps()).map { ($0.slug, $0) })
        } catch {
            appsBySlug = [:]
        }
        return records.map { record in
            let app = appsBySlug[record.slug]
            let name = (app?.config["name"] as? String) ?? record.slug
            let webUI = InstalledApp.resolveWebUITemplate(
                app?.config["webui"] as? String,
                ports: record.ports,
                options: record.options
            )
            let latest = (app?.config["version"] as? String) ?? record.version
            let updateAvailable = app != nil && latest != record.version
            let state = InstalledApp.State(record.state)
            return InstalledApp(
                slug: record.slug,
                name: name,
                state: state,
                hasIngress: record.ingress != nil,
                webUI: webUI,
                sharedFolders: SupervisorSharedFolders.sharedFolders(for: record.mappings),
                usesUART: record.usesUART,
                updateAvailable: updateAvailable,
                restartRequired: state == .running && restartRequiredSlugs.contains(record.slug),
                latestVersion: updateAvailable ? latest : nil
            )
        }
    }

    func updateApp(_ slug: String) async throws {
        guard let runtime, let appJobs else { throw SupervisorAppRuntimeError.unavailable }
        guard let existing = try await runtime.registry.get(slug) else {
            throw SupervisorAppRegistryError.notFound
        }
        guard let app = try await loadApps().first(where: { $0.slug == slug }) else {
            throw SupervisorAppRegistryError.notFound
        }
        let latest = (app.config["version"] as? String) ?? existing.version
        guard latest != existing.version else { return }
        let definition = try SupervisorAppDefinition(
            slug: app.slug, configuration: app.config, sourceDirectory: app.root
        )
        let notifyPanel = self.notifyPanel
        let (_, task) = try await appJobs.start(.appUpdate, slug: slug) {
            try await runtime.update(definition)
            if let previous = existing.ingress, previous.panel {
                let updated = try await runtime.registry.get(slug)?.ingress
                if updated != previous {
                    guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                    try await notifyPanel(slug, false)
                    if updated?.panel == true { try await notifyPanel(slug, true) }
                }
            }
        }
        _ = try await task.value
    }

    func installedApps() async -> [InstalledApp] {
        guard let runtime else { return [] }
        do {
            let restartRequired = await pendingRestartAppSlugs?() ?? []
            return installedApps(from: try await runtime.registry.all(), restartRequiredSlugs: restartRequired)
        } catch {
            return []
        }
    }

    func definition(for slug: String) async throws -> SupervisorAppDefinition {
        guard let app = try await loadApps().first(where: { $0.slug == slug }) else {
            throw SupervisorAppRegistryError.notFound
        }
        return try SupervisorAppDefinition(slug: app.slug, configuration: app.config, sourceDirectory: app.root)
    }

    func selfInfo(for record: SupervisorAppRecord, version: SupervisorAPIVersion = .v1) async -> SupervisorHTTPResponse {
        do {
            let app = try await loadApps().first(where: { $0.slug == record.slug })
            let details = try await installedDetails(record, app: app, version: version)
            return try json(["result": "ok", "data": details])
        } catch {
            UnifiedLogging.supervisor.error("unable to load app information: \(error.localizedDescription, privacy: .public)")
            return .error(500, "Unable to load app information")
        }
    }

    func selfOptions(for record: SupervisorAppRecord) -> SupervisorHTTPResponse {
        do {
            guard let options = try JSONSerialization.jsonObject(with: record.options) as? [String: Any] else {
                throw SupervisorAppRegistryError.invalidRecord
            }
            let exposed: [String: Any]
            if let resolver = secretResolver() {
                exposed = try SupervisorAppOptions.resolveSecrets(in: options, resolveSecret: resolver)
            } else {
                exposed = options
            }
            return try json(["result": "ok", "data": exposed])
        } catch {
            UnifiedLogging.supervisor.error("unable to load app configuration")
            return .error(500, "Unable to load app configuration")
        }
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
                    current[index] = try Self.readRepository(directory: path, slug: repository.slug, source: repository.source)
                    changed = true
                } catch {
                    UnifiedLogging.supervisor.error("unable to initialize app repository \(repository.slug, privacy: .public): \(error.localizedDescription, privacy: .public)")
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

    private static func runGit(_ arguments: [String]) async throws {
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

    private func appResource(_ resource: String, app: App?) -> SupervisorHTTPResponse {
        switch resource {
        case "icon", "logo":
            guard let image = app?.file(resource + ".png"),
                  let data = try? Self.readFile(image, limit: 10 * 1024 * 1024) else {
                return .error(404, "App image not found")
            }
            return SupervisorHTTPResponse(status: 200, contentType: "image/png", body: data)
        case "documentation":
            guard let app else {
                return SupervisorHTTPResponse(status: 200, contentType: "text/plain",
                                              body: Data("No documentation available.".utf8))
            }
            return textFile(app.root.appendingPathComponent("DOCS.md"), missing: "No documentation available.")
        case "changelog":
            guard let app else {
                return SupervisorHTTPResponse(status: 200, contentType: "text/plain",
                                              body: Data("No changelog available.".utf8))
            }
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
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        return request.method == "DELETE" && request.range == nil &&
            (request.body.isEmpty || emptyObject) && request.upload == nil
    }
}
