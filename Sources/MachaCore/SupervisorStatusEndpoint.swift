import CoreFoundation
import Darwin
import Foundation
import IOKit

actor SupervisorStatusEndpoint {
    struct Facts: Sendable {
        let supervisorVersion: String
        let supervisorVersionLatest: String?
        let supervisorUpdateAvailable: Bool
        let coreVersion: String
        let coreVersionLatest: String?
        let coreUpdateAvailable: Bool
        let image: String
        let guestAddress: String
        let gateway: String
        let subnet: String
        let hostname: String
        let operatingSystem: String
        let osVersionLatest: String?
        let osUpdateAvailable: Bool
        let board: String?
        let architecture: String
        let port: Int
        let ssl: Bool
        let diskFree: Double
        let diskTotal: Double
        let diskUsed: Double
        let healthy: Bool
        let internetAvailable: Bool
        let addons: [SupervisorAppsEndpoint.Summary.Addon]
        let addonsRepositories: [SupervisorAppsEndpoint.Summary.Repository]
        let features: [String]

        init(
            supervisorVersion: String,
            supervisorVersionLatest: String? = nil, supervisorUpdateAvailable: Bool? = nil,
            coreVersion: String,
            coreVersionLatest: String? = nil, coreUpdateAvailable: Bool? = nil,
            image: String,
            guestAddress: String, gateway: String, subnet: String,
            hostname: String, operatingSystem: String,
            osVersionLatest: String? = nil, osUpdateAvailable: Bool? = nil,
            board: String? = nil,
            architecture: String,
            port: Int, ssl: Bool, diskFree: Double, diskTotal: Double,
            diskUsed: Double, healthy: Bool, internetAvailable: Bool,
            addons: [SupervisorAppsEndpoint.Summary.Addon] = [],
            addonsRepositories: [SupervisorAppsEndpoint.Summary.Repository] = [],
            features: [String] = []
        ) {
            self.supervisorVersion = supervisorVersion
            self.supervisorVersionLatest = supervisorVersionLatest
            self.supervisorUpdateAvailable =
                supervisorUpdateAvailable
                ?? (supervisorVersionLatest.map {
                    MachaVersion.isNewer($0, than: supervisorVersion)
                } ?? false)
            self.coreVersion = coreVersion
            self.coreVersionLatest = coreVersionLatest
            self.coreUpdateAvailable =
                coreUpdateAvailable
                ?? (coreVersionLatest.map {
                    CoreVersion.isNewer($0, than: coreVersion)
                } ?? false)
            self.image = image
            self.guestAddress = guestAddress
            self.gateway = gateway
            self.subnet = subnet
            self.hostname = hostname
            self.operatingSystem = operatingSystem
            self.osVersionLatest = osVersionLatest
            self.osUpdateAvailable =
                osUpdateAvailable
                ?? (osVersionLatest.map {
                    MacOSVersion.isNewer($0, than: operatingSystem)
                } ?? false)
            self.board = board
            self.architecture = architecture
            self.port = port
            self.ssl = ssl
            self.diskFree = diskFree
            self.diskTotal = diskTotal
            self.diskUsed = diskUsed
            self.healthy = healthy
            self.internetAvailable = internetAvailable
            self.addons = addons
            self.addonsRepositories = addonsRepositories
            self.features = features
        }
    }

    typealias ReadFacts = @Sendable () async throws -> Facts
    private static let supportedChannels: Set<String> = ["stable", "beta", "dev"]
    private static let supportedLogLevels: Set<String> = ["debug", "info", "warning", "error", "critical"]
    private static let defaultFeatureFlags: [String: Bool] = ["supervisor_v2_api": true]

    private let readFacts: ReadFacts
    private let readSupervisorStats: @Sendable () -> SupervisorAppStats
    private let reconcileRepositories: (@Sendable ([String]) async throws -> Void)?
    private let refreshUpdates: (@Sendable () async throws -> Void)?
    private let repairSupervisor: (@Sendable () async throws -> Void)?
    private let updateSupervisor: (@Sendable (String?) async throws -> Void)?
    private let now: @Sendable () -> Date
    private let usesNTP: @Sendable () -> Bool
    private let isTimeSynchronized: @Sendable () -> Bool
    private let directory: URL?
    private var timezone: String
    private var country: String?
    private var coreBoot: Bool = true
    private var coreImage: String?
    private var corePort: Int?
    private var coreSSL: Bool?
    private var coreWatchdog: Bool = false
    private var coreAudioInput: String?
    private var coreAudioOutput: String?
    private var coreBackupsExcludeDatabase: Bool = false
    private var coreDuplicateLogFile: Bool = false
    private var coreRefreshToken: String?
    private var channel: String = "stable"
    private var logging: String = "info"
    private var debug: Bool = false
    private var debugBlock: Bool = false
    private var autoUpdate: Bool = false
    private var detectBlockingIO: Bool = false
    private var featureFlags: [String: Bool] = SupervisorStatusEndpoint.defaultFeatureFlags
    private var waitBoot: Int = 5

    init(
        timezone: String,
        now: @escaping @Sendable () -> Date = { Date() },
        usesNTP: @escaping @Sendable () -> Bool = { true },
        isTimeSynchronized: @escaping @Sendable () -> Bool = { true },
        readSupervisorStats: @escaping @Sendable () -> SupervisorAppStats = SupervisorStatusEndpoint
            .currentProcessStats,
        reconcileRepositories: (@Sendable ([String]) async throws -> Void)? = nil,
        refreshUpdates: (@Sendable () async throws -> Void)? = nil,
        repairSupervisor: (@Sendable () async throws -> Void)? = nil,
        updateSupervisor: (@Sendable (String?) async throws -> Void)? = nil,
        readFacts: @escaping ReadFacts
    ) {
        self.timezone = timezone
        self.directory = nil
        self.now = now
        self.usesNTP = usesNTP
        self.isTimeSynchronized = isTimeSynchronized
        self.readSupervisorStats = readSupervisorStats
        self.reconcileRepositories = reconcileRepositories
        self.refreshUpdates = refreshUpdates
        self.repairSupervisor = repairSupervisor
        self.updateSupervisor = updateSupervisor
        self.readFacts = readFacts
    }

    init(
        timezone: String, directory: URL,
        now: @escaping @Sendable () -> Date = { Date() },
        usesNTP: @escaping @Sendable () -> Bool = { true },
        isTimeSynchronized: @escaping @Sendable () -> Bool = { true },
        readSupervisorStats: @escaping @Sendable () -> SupervisorAppStats = SupervisorStatusEndpoint
            .currentProcessStats,
        reconcileRepositories: (@Sendable ([String]) async throws -> Void)? = nil,
        refreshUpdates: (@Sendable () async throws -> Void)? = nil,
        repairSupervisor: (@Sendable () async throws -> Void)? = nil,
        updateSupervisor: (@Sendable (String?) async throws -> Void)? = nil,
        readFacts: @escaping ReadFacts
    ) throws {
        let saved = try SupervisorSetup.readOptions(directory: directory)
        self.timezone = saved.timezone ?? timezone
        self.country = saved.country
        if let savedBoot = saved.coreBoot { self.coreBoot = savedBoot }
        self.coreImage = saved.coreImage
        self.corePort = saved.corePort
        self.coreSSL = saved.coreSSL
        if let savedWatchdog = saved.coreWatchdog { self.coreWatchdog = savedWatchdog }
        self.coreAudioInput = saved.coreAudioInput
        self.coreAudioOutput = saved.coreAudioOutput
        if let savedExcludeDB = saved.coreBackupsExcludeDatabase {
            self.coreBackupsExcludeDatabase = savedExcludeDB
        }
        if let savedDupLog = saved.coreDuplicateLogFile {
            self.coreDuplicateLogFile = savedDupLog
        }
        self.coreRefreshToken = saved.coreRefreshToken
        if let savedChannel = saved.channel, Self.supportedChannels.contains(savedChannel) {
            self.channel = savedChannel
        }
        if let savedLogging = saved.logging, Self.supportedLogLevels.contains(savedLogging) {
            self.logging = savedLogging
        }
        if let savedDebug = saved.debug { self.debug = savedDebug }
        if let savedDebugBlock = saved.debugBlock { self.debugBlock = savedDebugBlock }
        if let savedAutoUpdate = saved.autoUpdate { self.autoUpdate = savedAutoUpdate }
        if let savedDetectBlockingIO = saved.detectBlockingIO { self.detectBlockingIO = savedDetectBlockingIO }
        if let savedFeatureFlags = saved.featureFlags {
            self.featureFlags = Self.defaultFeatureFlags.merging(savedFeatureFlags) { _, new in new }
        }
        if let savedWaitBoot = saved.waitBoot, savedWaitBoot >= 1 {
            self.waitBoot = savedWaitBoot
        }
        self.directory = directory
        self.now = now
        self.usesNTP = usesNTP
        self.isTimeSynchronized = isTimeSynchronized
        self.readSupervisorStats = readSupervisorStats
        self.reconcileRepositories = reconcileRepositories
        self.refreshUpdates = refreshUpdates
        self.repairSupervisor = repairSupervisor
        self.updateSupervisor = updateSupervisor
        self.readFacts = readFacts
    }

    var currentTimezone: String { timezone }
    var currentChannel: String { channel }
    var currentCoreImage: String? { coreImage }
    var currentCorePort: Int? { corePort }
    var currentCoreSSL: Bool? { coreSSL }

    private func currentPersistedOptions(
        timezone: String? = nil, country: String?? = nil,
        coreBoot: Bool? = nil, coreImage: String?? = nil,
        corePort: Int?? = nil, coreSSL: Bool?? = nil,
        coreWatchdog: Bool? = nil, coreAudioInput: String?? = nil,
        coreAudioOutput: String?? = nil, coreBackupsExcludeDatabase: Bool? = nil,
        coreDuplicateLogFile: Bool? = nil, coreRefreshToken: String?? = nil,
        channel: String? = nil, logging: String? = nil,
        debug: Bool? = nil, debugBlock: Bool? = nil,
        autoUpdate: Bool? = nil, detectBlockingIO: Bool? = nil,
        featureFlags: [String: Bool]? = nil, waitBoot: Int? = nil
    ) -> SupervisorSetup.Options {
        SupervisorSetup.Options(
            timezone: timezone ?? self.timezone,
            country: country ?? self.country,
            coreBoot: coreBoot ?? self.coreBoot,
            coreImage: coreImage ?? self.coreImage,
            corePort: corePort ?? self.corePort,
            coreSSL: coreSSL ?? self.coreSSL,
            coreWatchdog: coreWatchdog ?? self.coreWatchdog,
            coreAudioInput: coreAudioInput ?? self.coreAudioInput,
            coreAudioOutput: coreAudioOutput ?? self.coreAudioOutput,
            coreBackupsExcludeDatabase: coreBackupsExcludeDatabase ?? self.coreBackupsExcludeDatabase,
            coreDuplicateLogFile: coreDuplicateLogFile ?? self.coreDuplicateLogFile,
            coreRefreshToken: coreRefreshToken ?? self.coreRefreshToken,
            channel: channel ?? self.channel,
            logging: logging ?? self.logging,
            debug: debug ?? self.debug,
            debugBlock: debugBlock ?? self.debugBlock,
            autoUpdate: autoUpdate ?? self.autoUpdate,
            detectBlockingIO: detectBlockingIO ?? self.detectBlockingIO,
            featureFlags: featureFlags ?? self.featureFlags,
            waitBoot: waitBoot ?? self.waitBoot
        )
    }

    func setTimezone(_ identifier: String) throws {
        guard TimeZone(identifier: identifier) != nil else {
            throw SupervisorTimeError.invalidTimezone
        }
        let optionsToSave = currentPersistedOptions(timezone: identifier)
        if let directory {
            try SupervisorSetup.saveOptions(optionsToSave, directory: directory)
        }
        timezone = identifier
    }

    func currentCoreVersion() async -> String {
        (try? await readFacts().coreVersion) ?? CoreVersion.minimumSupportedString
    }

    func currentFacts() async throws -> Facts {
        try await readFacts()
    }

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) async
        -> SupervisorHTTPResponse
    {
        guard let target = URLComponents(string: request.target), target.scheme == nil, target.host == nil,
            target.percentEncodedPath == target.path
        else {
            return .error(400, "Invalid request target")
        }
        if target.path == "/supervisor/update" {
            return await handleSupervisorUpdate(request)
        }
        if target.path == "/supervisor/restart" {
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(400, "Supervisor restart is not supported in macHA")
        }
        if target.path == "/supervisor/reload" || target.path == "/refresh_updates" || target.path == "/reload_updates"
        {
            return await handleRefreshAction(request)
        }
        if target.path == "/supervisor/repair" {
            return await handleRepair(request)
        }
        if target.path == "/supervisor/options" {
            return await updateOptions(request)
        }
        if target.path == "/core/options" {
            return updateCoreOptions(request)
        }
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.range == nil, request.body.isEmpty || emptyObject, request.upload == nil else {
            return .error(400, "Invalid Supervisor status request")
        }
        do {
            if target.path == "/supervisor/stats" {
                return try Self.success(readSupervisorStats().json(version: version))
            }
            let facts = try await readFacts()
            let null = NSNull()
            let data: [String: Any]
            switch target.path {
            case "/supervisor/ping":
                data = [:]
            case "/info":
                data = [
                    "supervisor": facts.supervisorVersion, "homeassistant": facts.coreVersion,
                    "hassos": facts.operatingSystem, "docker": "not installed", "hostname": facts.hostname,
                    "operating_system": facts.operatingSystem, "features": facts.features,
                    "machine": null, "machine_id": null, "arch": facts.architecture,
                    "state": "running", "supported_arch": [facts.architecture],
                    "supported": true, "channel": channel, "logging": logging, "timezone": timezone,
                ]
            case "/core/info":
                data = [
                    "version": facts.coreVersion,
                    "version_latest": facts.coreVersionLatest as Any? ?? null,
                    "update_available": facts.coreUpdateAvailable,
                    "machine": null, "ip_address": facts.guestAddress, "arch": facts.architecture,
                    "image": coreImage ?? facts.image, "boot": coreBoot, "port": corePort ?? facts.port,
                    "ssl": coreSSL ?? facts.ssl,
                    "watchdog": coreWatchdog,
                    "audio_input": coreAudioInput as Any? ?? null,
                    "audio_output": coreAudioOutput as Any? ?? null,
                    "backups_exclude_database": coreBackupsExcludeDatabase,
                    "duplicate_log_file": coreDuplicateLogFile,
                ]
            case "/supervisor/info":
                var info: [String: Any] = [
                    "version": facts.supervisorVersion,
                    "version_latest": facts.supervisorVersionLatest as Any? ?? null,
                    "update_available": facts.supervisorUpdateAvailable,
                    "channel": channel, "version_url": null, "os_update_repo": null,
                    "arch": facts.architecture, "supported": true,
                    "healthy": facts.healthy, "ip_address": facts.gateway, "timezone": timezone,
                    "logging": logging, "debug": debug, "debug_block": debugBlock, "diagnostics": false,
                    "auto_update": autoUpdate, "country": country as Any? ?? null,
                    "detect_blocking_io": detectBlockingIO, "feature_flags": featureFlags,
                ]
                if version == .v1 {
                    info["wait_boot"] = waitBoot
                    info["addons"] = facts.addons.map(\.json)
                    info["addons_repositories"] = facts.addonsRepositories.map(\.json)
                }
                data = info
            case "/available_updates":
                var updates: [[String: Any]] = []
                if facts.supervisorUpdateAvailable {
                    updates.append([
                        "update_type": "supervisor",
                        "name": "macHA",
                        "icon": null,
                        "panel_path": "/update-available/supervisor",
                        "version_latest": facts.supervisorVersionLatest as Any? ?? null,
                    ])
                }
                if facts.coreUpdateAvailable {
                    updates.append([
                        "update_type": "core",
                        "name": "Home Assistant Core",
                        "icon": null,
                        "panel_path": "/update-available/core",
                        "version_latest": facts.coreVersionLatest as Any? ?? null,
                    ])
                }
                if facts.osUpdateAvailable {
                    updates.append([
                        "update_type": "os",
                        "name": "macOS",
                        "icon": null,
                        "panel_path": "/update-available/os",
                        "version_latest": facts.osVersionLatest as Any? ?? null,
                    ])
                }
                let updateType = version == .v2 ? "app" : "addon"
                updates.append(
                    contentsOf: facts.addons
                        .filter(\.updateAvailable)
                        .map { addon in
                            [
                                "update_type": updateType,
                                "name": addon.name,
                                "icon": addon.icon ? "/addons/\(addon.slug)/icon" : null,
                                "panel_path": "/hassio/addon/\(addon.slug)",
                                "version_latest": addon.versionLatest as Any? ?? null,
                            ]
                        })
                data = ["available_updates": updates]
            case "/os/info":
                data = [
                    "version": facts.operatingSystem,
                    "version_latest": facts.osVersionLatest as Any? ?? null,
                    "version_pending": null,
                    "update_available": facts.osUpdateAvailable,
                    "board": facts.board as Any? ?? null, "boot": null, "data_disk": null,
                    "boot_slots": [String: String](),
                ]
            case "/host/info":
                data = [
                    "agent_version": null, "apparmor_version": null, "chassis": null,
                    "virtualization": "Apple Virtualization", "cpe": null, "deployment": null,
                    "disk_free": facts.diskFree, "disk_total": facts.diskTotal, "disk_used": facts.diskUsed,
                    "disk_life_time": null, "features": facts.features, "hostname": facts.hostname,
                    "llmnr_hostname": null, "kernel": null, "operating_system": facts.operatingSystem,
                    "timezone": timezone,
                    "dt_utc": SupervisorTimeEndpoint.formatISO8601(now(), timeZone: .gmt),
                    "dt_synchronized": isTimeSynchronized(),
                    "use_ntp": usesNTP(),
                    "startup_time": null, "boot_timestamp": null, "broadcast_llmnr": null,
                    "broadcast_mdns": null,
                ]
            case "/network/info":
                data = [
                    "interfaces": [[String: String]](),
                    "docker": [
                        "interface": "vmnet", "address": facts.subnet,
                        "gateway": facts.gateway, "dns": facts.gateway,
                    ],
                    "host_internet": null, "supervisor_internet": facts.internetAvailable,
                ]
            case "/mounts":
                data = ["mounts": [String](), "default_backup_mount": null]
            case "/ingress/panels":
                data = ["panels": [String: String]()]
            default:
                return .error(404, "Not Found")
            }
            return try Self.success(data)
        } catch {
            UnifiedLogging.supervisor.error("unable to read Supervisor status")
            return .error(500, "Unable to read Supervisor status")
        }
    }

    private func handleSupervisorUpdate(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil else {
            return .error(400, "Invalid Supervisor update request")
        }
        var requestedVersion: String?
        if !request.body.isEmpty {
            guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                object.keys.allSatisfy({ $0 == "version" })
            else {
                return .error(400, "Invalid Supervisor update request")
            }
            if let rawVersion = object["version"], !(rawVersion is NSNull) {
                guard let versionString = rawVersion as? String, !versionString.isEmpty else {
                    return .error(400, "Invalid Supervisor version")
                }
                requestedVersion = versionString
            }
        }
        guard let updateSupervisor else {
            return .error(400, "Supervisor updates are not available in macHA")
        }
        do {
            try await updateSupervisor(requestedVersion)
            return try Self.success([:])
        } catch let error as MachaUpdateError {
            switch error {
            case .notAppBundle, .appTranslocated, .destinationNotWritable,
                .noUpdateAvailable, .versionMismatch, .updateInProgress:
                return .error(400, error.localizedDescription)
            default:
                return .error(500, error.localizedDescription)
            }
        } catch let error as SupervisorLifecycleError {
            return .error(400, error.localizedDescription)
        } catch {
            UnifiedLogging.supervisor.error(
                "unable to update Supervisor: \(error.localizedDescription, privacy: .public)")
            return .error(500, error.localizedDescription)
        }
    }

    private func handleRefreshAction(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.range == nil, request.upload == nil, request.body.isEmpty || emptyObject else {
            return .error(400, "Invalid Supervisor refresh request")
        }
        do {
            try await refreshUpdates?()
            return try Self.success([:])
        } catch {
            UnifiedLogging.supervisor.error("unable to refresh Supervisor updates")
            return .error(500, "Unable to refresh updates")
        }
    }

    private func handleRepair(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.range == nil, request.upload == nil, request.body.isEmpty || emptyObject else {
            return .error(400, "Invalid Supervisor repair request")
        }
        do {
            try await repairSupervisor?()
            return try Self.success([:])
        } catch {
            UnifiedLogging.supervisor.error("unable to repair Supervisor")
            return .error(500, "Unable to repair Supervisor")
        }
    }

    private func updateOptions(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        let allowedKeys: Set<String> = [
            "timezone", "country", "diagnostics", "channel", "logging",
            "debug", "debug_block", "auto_update", "detect_blocking_io",
            "feature_flags", "addons_repositories", "wait_boot",
        ]
        guard request.range == nil, request.upload == nil,
            let value = try? JSONSerialization.jsonObject(with: request.body),
            let options = value as? [String: Any],
            options.keys.allSatisfy({ allowedKeys.contains($0) })
        else {
            return .error(400, "Unsupported Supervisor options")
        }
        if let diagnostics = options["diagnostics"] {
            guard let bool = Self.strictBool(diagnostics), !bool else {
                return .error(400, "Supervisor diagnostics are not available")
            }
        }
        var newTimezone = timezone
        if let value = options["timezone"] {
            guard let name = value as? String, TimeZone(identifier: name) != nil else {
                return .error(400, "Invalid timezone")
            }
            newTimezone = name
        }
        var newCountry = country
        if let value = options["country"] {
            if value is NSNull {
                newCountry = nil
            } else if let code = value as? String, code.utf8.count == 2,
                code.utf8.allSatisfy({ (65...90).contains($0) })
            {
                newCountry = code
            } else {
                return .error(400, "Invalid country")
            }
        }
        var newChannel = channel
        if let value = options["channel"] {
            guard let name = value as? String, Self.supportedChannels.contains(name) else {
                return .error(400, "Invalid Supervisor channel")
            }
            newChannel = name
        }
        var newLogging = logging
        if let value = options["logging"] {
            guard let level = value as? String, Self.supportedLogLevels.contains(level) else {
                return .error(400, "Invalid logging level")
            }
            newLogging = level
        }
        var newDebug = debug
        if let value = options["debug"] {
            guard let bool = Self.strictBool(value) else { return .error(400, "Invalid debug option") }
            newDebug = bool
        }
        var newDebugBlock = debugBlock
        if let value = options["debug_block"] {
            guard let bool = Self.strictBool(value) else { return .error(400, "Invalid debug_block option") }
            newDebugBlock = bool
        }
        var newAutoUpdate = autoUpdate
        if let value = options["auto_update"] {
            guard let bool = Self.strictBool(value) else { return .error(400, "Invalid auto_update option") }
            newAutoUpdate = bool
        }
        var newDetectBlockingIO = detectBlockingIO
        if let value = options["detect_blocking_io"] {
            guard let bool = Self.strictBool(value) else { return .error(400, "Invalid detect_blocking_io option") }
            newDetectBlockingIO = bool
        }
        var newFeatureFlags = featureFlags
        if let value = options["feature_flags"] {
            guard let rawFlags = value as? [String: Any] else {
                return .error(400, "Invalid feature_flags option")
            }
            for (flagName, rawFlagValue) in rawFlags {
                guard !flagName.isEmpty, let bool = Self.strictBool(rawFlagValue) else {
                    return .error(400, "Invalid feature_flags option")
                }
                newFeatureFlags[flagName] = bool
            }
        }
        var newWaitBoot = waitBoot
        if let value = options["wait_boot"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                number.doubleValue == Double(number.intValue), number.intValue >= 1
            else {
                return .error(400, "Invalid wait_boot option")
            }
            newWaitBoot = number.intValue
        }
        var requestedRepositories: [String]?
        if let value = options["addons_repositories"] {
            guard let repos = value as? [String] else {
                return .error(400, "Invalid addons_repositories option")
            }
            guard reconcileRepositories != nil else {
                return .error(400, "App repository management is not available")
            }
            requestedRepositories = repos
        }
        if let requestedRepositories, let reconcileRepositories {
            do {
                try await reconcileRepositories(requestedRepositories)
            } catch let error as SupervisorAppsError {
                return .error(400, error.localizedDescription)
            } catch {
                UnifiedLogging.supervisor.error("unable to reconcile Supervisor repositories")
                return .error(500, "Unable to update app repositories")
            }
        }
        let optionsToSave = currentPersistedOptions(
            timezone: newTimezone, country: .some(newCountry),
            channel: newChannel, logging: newLogging,
            debug: newDebug, debugBlock: newDebugBlock,
            autoUpdate: newAutoUpdate, detectBlockingIO: newDetectBlockingIO,
            featureFlags: newFeatureFlags, waitBoot: newWaitBoot
        )
        do {
            if let directory {
                try SupervisorSetup.saveOptions(optionsToSave, directory: directory)
            }
            timezone = newTimezone
            country = newCountry
            channel = newChannel
            logging = newLogging
            debug = newDebug
            debugBlock = newDebugBlock
            autoUpdate = newAutoUpdate
            detectBlockingIO = newDetectBlockingIO
            featureFlags = newFeatureFlags
            waitBoot = newWaitBoot
            return try Self.success([:])
        } catch {
            UnifiedLogging.supervisor.error("unable to persist Supervisor options")
            return .error(500, "Unable to update Supervisor options")
        }
    }

    private func updateCoreOptions(_ request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        let allowedKeys: Set<String> = [
            "boot", "image", "port", "ssl", "watchdog",
            "audio_input", "audio_output", "backups_exclude_database",
            "duplicate_log_file", "refresh_token",
        ]
        guard request.range == nil, request.upload == nil,
            let value = try? JSONSerialization.jsonObject(with: request.body),
            let options = value as? [String: Any],
            options.keys.allSatisfy({ allowedKeys.contains($0) })
        else {
            return .error(400, "Unsupported Core options")
        }
        var newBoot = coreBoot
        if let raw = options["boot"] {
            guard let bool = Self.strictBool(raw) else { return .error(400, "Invalid Core boot option") }
            newBoot = bool
        }
        var newImage = coreImage
        if let raw = options["image"] {
            if raw is NSNull {
                newImage = nil
            } else if let str = raw as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                newImage = str
            } else {
                return .error(400, "Invalid Core image option")
            }
        }
        var newPort = corePort
        if let port = options["port"] {
            guard let value = port as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                value.doubleValue == Double(value.intValue), (1...65535).contains(value.intValue)
            else {
                return .error(400, "Invalid Core port")
            }
            newPort = value.intValue
        }
        var newSSL = coreSSL
        if let ssl = options["ssl"] {
            guard let bool = Self.strictBool(ssl) else {
                return .error(400, "Invalid Core SSL option")
            }
            newSSL = bool
        }
        var newWatchdog = coreWatchdog
        if let raw = options["watchdog"] {
            guard let bool = Self.strictBool(raw) else { return .error(400, "Invalid Core watchdog option") }
            newWatchdog = bool
        }
        var newAudioInput = coreAudioInput
        if let raw = options["audio_input"] {
            if raw is NSNull {
                newAudioInput = nil
            } else if let str = raw as? String {
                newAudioInput = str
            } else {
                return .error(400, "Invalid Core audio_input option")
            }
        }
        var newAudioOutput = coreAudioOutput
        if let raw = options["audio_output"] {
            if raw is NSNull {
                newAudioOutput = nil
            } else if let str = raw as? String {
                newAudioOutput = str
            } else {
                return .error(400, "Invalid Core audio_output option")
            }
        }
        var newBackupsExcludeDatabase = coreBackupsExcludeDatabase
        if let raw = options["backups_exclude_database"] {
            guard let bool = Self.strictBool(raw) else {
                return .error(400, "Invalid Core backups_exclude_database option")
            }
            newBackupsExcludeDatabase = bool
        }
        var newDuplicateLogFile = coreDuplicateLogFile
        if let raw = options["duplicate_log_file"] {
            guard let bool = Self.strictBool(raw) else {
                return .error(400, "Invalid Core duplicate_log_file option")
            }
            newDuplicateLogFile = bool
        }
        var newRefreshToken = coreRefreshToken
        if let raw = options["refresh_token"] {
            if raw is NSNull {
                newRefreshToken = nil
            } else if let str = raw as? String {
                newRefreshToken = str
            } else {
                return .error(400, "Invalid Core refresh_token option")
            }
        }
        let optionsToSave = currentPersistedOptions(
            coreBoot: newBoot, coreImage: .some(newImage),
            corePort: .some(newPort), coreSSL: .some(newSSL),
            coreWatchdog: newWatchdog, coreAudioInput: .some(newAudioInput),
            coreAudioOutput: .some(newAudioOutput),
            coreBackupsExcludeDatabase: newBackupsExcludeDatabase,
            coreDuplicateLogFile: newDuplicateLogFile,
            coreRefreshToken: .some(newRefreshToken)
        )
        do {
            if let directory {
                try SupervisorSetup.saveOptions(optionsToSave, directory: directory)
            }
            coreBoot = newBoot
            coreImage = newImage
            corePort = newPort
            coreSSL = newSSL
            coreWatchdog = newWatchdog
            coreAudioInput = newAudioInput
            coreAudioOutput = newAudioOutput
            coreBackupsExcludeDatabase = newBackupsExcludeDatabase
            coreDuplicateLogFile = newDuplicateLogFile
            coreRefreshToken = newRefreshToken
            return try Self.success([:])
        } catch {
            UnifiedLogging.supervisor.error("unable to persist Core options")
            return .error(500, "Unable to update Core options")
        }
    }

    private static func strictBool(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return number.boolValue
    }

    static func currentProcessStats() -> SupervisorAppStats {
        var basicInfo = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let memoryUsage: UInt64
        let basicResult = withUnsafeMutablePointer(to: &basicInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &basicCount)
            }
        }
        memoryUsage = basicResult == KERN_SUCCESS ? basicInfo.resident_size : 0
        let memoryLimit = ProcessInfo.processInfo.physicalMemory
        let memoryPercent =
            memoryLimit > 0
            ? ((Double(memoryUsage) / Double(memoryLimit)) * 10_000.0).rounded() / 100.0
            : 0.0

        var timesInfo = task_thread_times_info()
        var timesCount = mach_msg_type_number_t(
            MemoryLayout<task_thread_times_info>.size / MemoryLayout<natural_t>.size)
        let cpuUsage: UInt64
        let timesResult = withUnsafeMutablePointer(to: &timesInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(timesCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), $0, &timesCount)
            }
        }
        if timesResult == KERN_SUCCESS {
            let userNs =
                UInt64(timesInfo.user_time.seconds) * 1_000_000_000
                + UInt64(timesInfo.user_time.microseconds) * 1_000
            let sysNs =
                UInt64(timesInfo.system_time.seconds) * 1_000_000_000
                + UInt64(timesInfo.system_time.microseconds) * 1_000
            cpuUsage = userNs + sysNs
        } else {
            cpuUsage = 0
        }

        return SupervisorAppStats(
            cpuPercent: 0.0,
            cpuUsage: cpuUsage,
            cpuSystemUsage: 0,
            onlineCPUs: ProcessInfo.processInfo.processorCount,
            memoryUsage: memoryUsage,
            memoryLimit: memoryLimit,
            memoryPercent: memoryPercent,
            networkRx: 0,
            networkTx: 0,
            blkRead: 0,
            blkWrite: 0
        )
    }

    static func hostOperatingSystemString(
        _ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        if version.patchVersion > 0 {
            return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        }
        return "macOS \(version.majorVersion).\(version.minorVersion)"
    }

    static func hostBoardString() -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        if entry != IO_OBJECT_NULL {
            defer { IOObjectRelease(entry) }
            let raw = IORegistryEntryCreateCFProperty(
                entry,
                "product-name" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue()
            if let productName = decodeIORegistryString(raw) {
                return productName
            }
        }
        return sysctlString("hw.model")
    }

    static func decodeIORegistryString(_ value: Any?) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let data = value as? Data {
            let bytes = data.prefix { $0 != 0 }
            guard let string = String(data: bytes, encoding: .utf8) else { return nil }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix(size).prefix(while: { $0 != 0 })
        let value = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func success(_ data: [String: Any]) throws -> SupervisorHTTPResponse {
        SupervisorHTTPResponse(
            status: 200, contentType: "application/json",
            body: try JSONSerialization.data(withJSONObject: ["result": "ok", "data": data]))
    }
}
