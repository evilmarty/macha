import CoreFoundation
import CryptoKit
import Foundation
import Yams
import os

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
                    "icon": icon,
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

    struct Repository: Codable, Sendable {
        let slug: String
        let name: String
        let source: String
        let url: String
        let maintainer: String

        var json: [String: Any] {
            ["slug": slug, "name": name, "source": source, "url": url, "maintainer": maintainer]
        }
    }

    struct RepositoryState: Codable {
        let version: Int
        var repositories: [Repository]
    }

    static let officialRepository = Repository(
        slug: "core", name: "Home Assistant Apps", source: "https://github.com/home-assistant/apps",
        url: "https://github.com/home-assistant/apps", maintainer: "Home Assistant"
    )

    struct App {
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
                "version_latest": version ?? "",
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
            value["long_description"] =
                file("README.md").flatMap {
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
                )
            else {
                return [:]
            }
            var result: [String: Any] = [:]
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let ext = entry.pathExtension.lowercased()
                guard ["yaml", "yml", "json"].contains(ext),
                    let itemValues = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                    itemValues.isRegularFile == true, itemValues.isSymbolicLink != true
                else {
                    continue
                }
                let language = entry.deletingPathExtension().lastPathComponent
                guard !language.isEmpty, language.utf8.count <= 32,
                    language.utf8.allSatisfy({
                        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
                            || $0 == 45
                    }),
                    let mapping = try? SupervisorAppsEndpoint.readMapping(entry),
                    JSONSerialization.isValidJSONObject(mapping)
                else {
                    continue
                }
                result[language] = mapping
            }
            return result
        }

        func file(_ name: String) -> URL? {
            let url = root.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                values.isRegularFile == true, values.isSymbolicLink != true
            else { return nil }
            return url
        }
    }

    let directory: URL
    let stateFile: URL
    let repositoryDirectory: URL
    let runGit: @Sendable ([String]) async throws -> Void
    let bootID: String
    var report: @Sendable (String) -> Void = { _ in }
    var runtime: SupervisorAppRuntime?
    var appJobs: SupervisorAppJobs?
    var appLogs: SupervisorAppLogs?
    var ingress: SupervisorIngress?
    var sharedDirectory: URL?
    var isPwnedEnabled: (@Sendable () async -> Bool)?
    var pendingRestartAppSlugs: (@Sendable () async -> Set<String>)?
    var pwnedLookup: SupervisorPwnedCheck.RangeLookup = SupervisorPwnedCheck.fetchHIBPRange
    var notifyPanel: (@Sendable (String, Bool) async throws -> Void)?
    let preUpdateBackup = OSAllocatedUnfairLock<(@Sendable (String, String) async throws -> Void)?>(initialState: nil)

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
            descriptors.append(
                try SupervisorAppBackup.Descriptor.from(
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
                record.state == .running || record.state == .starting
            else { continue }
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
                UnifiedLogging.supervisor.error(
                    "unable to restart app \(slug, privacy: .public) after backup/restore: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    init(
        directory: URL,
        bootID: String = SupervisorHostEndpoint.currentBootID(),
        runGit: @escaping @Sendable ([String]) async throws -> Void = SupervisorAppsEndpoint.runGit
    ) throws {
        self.directory = directory
        self.bootID = bootID
        self.runGit = runGit
        stateFile = directory.appendingPathComponent("repositories.plist")
        repositoryDirectory = directory.appendingPathComponent("repositories", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: repositoryDirectory,
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    func attach(
        runtime: SupervisorAppRuntime, jobs: SupervisorAppJobs, logs: SupervisorAppLogs,
        ingress: SupervisorIngress? = nil,
        sharedDirectory: URL? = nil,
        isPwnedEnabled: (@Sendable () async -> Bool)? = nil,
        pendingRestartAppSlugs: (@Sendable () async -> Set<String>)? = nil,
        pwnedLookup: @escaping SupervisorPwnedCheck.RangeLookup = SupervisorPwnedCheck.fetchHIBPRange,
        notifyPanel: (@Sendable (String, Bool) async throws -> Void)? = nil,
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) {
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

    func retryJobNotifications() async throws {
        try await appJobs?.retryNotifications()
    }

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) async
        -> SupervisorHTTPResponse
    {
        guard let url = URLComponents(string: request.target), url.scheme == nil, url.host == nil,
            url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid app request")
        }
        let prefix = version == .v2 ? "apps" : "addons"
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let isDirectAppLog =
            (parts.count == 3 || parts.count == 4) && parts[0] == prefix && parts[2] == "logs"
            && (parts.count == 3 || ["latest", "follow"].contains(parts[3]))
        let isBootAppLog =
            (parts.count == 5 || parts.count == 6) && parts[0] == prefix && parts[2] == "logs" && parts[3] == "boots"
            && (parts.count == 5 || ["latest", "follow"].contains(parts[5]))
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
            let allowedAppActions =
                version == .v2
                ? ["rebuild", "uninstall", "start", "stop", "restart", "options"]
                : ["install", "update", "rebuild", "uninstall", "start", "stop", "restart", "options"]
            if request.method == "POST", parts.count == 3, parts[0] == prefix,
                allowedAppActions.contains(parts[2])
            {
                return await operation(parts[2], slug: parts[1], request: request)
            }
            if request.method == "POST", parts.count == 4, parts[0] == "store", parts[1] == prefix,
                ["install", "update"].contains(parts[3])
            {
                return await operation(parts[3], slug: parts[2], request: request)
            }
            if request.method == "POST", parts.count == 5, parts[0] == "store", parts[1] == prefix,
                ["install", "update"].contains(parts[3])
            {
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
                let emptyObject =
                    (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
                guard request.method == "GET", request.upload == nil,
                    request.body.isEmpty || emptyObject
                else {
                    return .error(400, "Invalid app log request")
                }
                guard SupervisorAppRecord.validSlug(parts[1]), let runtime, let appLogs,
                    try await runtime.registry.get(parts[1]) != nil
                else {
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
                ["info", "icon", "logo", "documentation", "changelog"].contains(parts[2])
            {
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
                return try json([
                    "result": "ok",
                    "data": [
                        prefix: apps.map { app in
                            Self.storeModel(app, record: records.first { $0.slug == app.slug }, version: version)
                        },
                        "repositories": try repositories().map(\.json),
                    ],
                ])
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
                return try json([
                    "result": "ok",
                    "data": [
                        prefix: apps.map { app in
                            Self.storeModel(app, record: records.first { $0.slug == app.slug }, version: version)
                        }
                    ],
                ])
            }
            if parts.count >= 3, parts[1] == prefix {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validRead(request) else { return .error(400, "Invalid app request") }
                let apps = try await loadApps()
                guard let app = apps.first(where: { $0.slug == parts[2] }) else {
                    return .error(404, "App not found")
                }
                if parts.count == 3
                    || (parts.count == 4
                        && !["availability", "changelog", "documentation", "icon", "logo"].contains(parts[3]))
                {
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
                        let value = try? JSONDecoder().decode(AddRepository.self, from: request.body)
                    else {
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
            UnifiedLogging.supervisor.error(
                "unable to read app repository data: \(error.localizedDescription, privacy: .public)")
            return .error(500, "Unable to read app repository data")
        }
    }

    private struct AddRepository: Decodable {
        let repository: String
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

    func selfInfo(for record: SupervisorAppRecord, version: SupervisorAPIVersion = .v1) async -> SupervisorHTTPResponse
    {
        do {
            let app = try await loadApps().first(where: { $0.slug == record.slug })
            let details = try await installedDetails(record, app: app, version: version)
            return try json(["result": "ok", "data": details])
        } catch {
            UnifiedLogging.supervisor.error(
                "unable to load app information: \(error.localizedDescription, privacy: .public)")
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

}
