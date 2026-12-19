import CoreFoundation
import Foundation

actor SupervisorStatusEndpoint {
    struct Facts: Sendable {
        let supervisorVersion: String
        let coreVersion: String
        let image: String
        let guestAddress: String
        let gateway: String
        let subnet: String
        let hostname: String
        let operatingSystem: String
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

        init(supervisorVersion: String, coreVersion: String, image: String,
             guestAddress: String, gateway: String, subnet: String,
             hostname: String, operatingSystem: String, architecture: String,
             port: Int, ssl: Bool, diskFree: Double, diskTotal: Double,
             diskUsed: Double, healthy: Bool, internetAvailable: Bool,
             addons: [SupervisorAppsEndpoint.Summary.Addon] = [],
             addonsRepositories: [SupervisorAppsEndpoint.Summary.Repository] = []) {
            self.supervisorVersion = supervisorVersion
            self.coreVersion = coreVersion
            self.image = image
            self.guestAddress = guestAddress
            self.gateway = gateway
            self.subnet = subnet
            self.hostname = hostname
            self.operatingSystem = operatingSystem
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
        }
    }

    typealias ReadFacts = @Sendable () async throws -> Facts
    private let readFacts: ReadFacts
    private let now: @Sendable () -> Date
    private let usesNTP: @Sendable () -> Bool
    private let isTimeSynchronized: @Sendable () -> Bool
    private let directory: URL?
    private var timezone: String
    private var country: String?
    private var corePort: Int?
    private var coreSSL: Bool?

    init(timezone: String,
         now: @escaping @Sendable () -> Date = { Date() },
         usesNTP: @escaping @Sendable () -> Bool = { true },
         isTimeSynchronized: @escaping @Sendable () -> Bool = { true },
         readFacts: @escaping ReadFacts) {
        self.timezone = timezone
        self.directory = nil
        self.now = now
        self.usesNTP = usesNTP
        self.isTimeSynchronized = isTimeSynchronized
        self.readFacts = readFacts
    }

    init(timezone: String, directory: URL,
         now: @escaping @Sendable () -> Date = { Date() },
         usesNTP: @escaping @Sendable () -> Bool = { true },
         isTimeSynchronized: @escaping @Sendable () -> Bool = { true },
         readFacts: @escaping ReadFacts) throws {
        let saved = try SupervisorSetup.readOptions(directory: directory)
        self.timezone = saved.timezone ?? timezone
        self.country = saved.country
        self.corePort = saved.corePort
        self.coreSSL = saved.coreSSL
        self.directory = directory
        self.now = now
        self.usesNTP = usesNTP
        self.isTimeSynchronized = isTimeSynchronized
        self.readFacts = readFacts
    }

    var currentTimezone: String { timezone }
    var currentCorePort: Int? { corePort }
    var currentCoreSSL: Bool? { coreSSL }

    func setTimezone(_ identifier: String) throws {
        guard TimeZone(identifier: identifier) != nil else {
            throw SupervisorTimeError.invalidTimezone
        }
        let optionsToSave = SupervisorSetup.Options(
            timezone: identifier, country: country, corePort: corePort, coreSSL: coreSSL
        )
        if let directory {
            try SupervisorSetup.saveOptions(optionsToSave, directory: directory)
        }
        timezone = identifier
    }

    func currentCoreVersion() async -> String {
        (try? await readFacts().coreVersion) ?? MachaRuntime.supervisedCoreVersion
    }

    func currentFacts() async throws -> Facts {
        try await readFacts()
    }

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) async -> SupervisorHTTPResponse {
        guard let target = URLComponents(string: request.target), target.scheme == nil, target.host == nil,
              target.percentEncodedPath == target.path else {
            return .error(400, "Invalid request target")
        }
        if target.path == "/supervisor/update" {
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(400, "Supervisor updates are not available in macha")
        }
        if target.path == "/supervisor/options" {
            return updateOptions(request)
        }
        if target.path == "/core/options" {
            return updateCoreOptions(request)
        }
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.range == nil, (request.body.isEmpty || emptyObject), request.upload == nil else {
            return .error(400, "Invalid Supervisor status request")
        }
        do {
            let facts = try await readFacts()
            let null = NSNull()
            let data: [String: Any]
            switch target.path {
            case "/supervisor/ping":
                data = [:]
            case "/info":
                data = [
                    "supervisor": facts.supervisorVersion, "homeassistant": facts.coreVersion,
                    "hassos": null, "docker": "not installed", "hostname": facts.hostname,
                    "operating_system": facts.operatingSystem, "features": [String](),
                    "machine": null, "machine_id": null, "arch": facts.architecture,
                    "state": "running", "supported_arch": [facts.architecture],
                    "supported": false, "channel": "stable", "logging": "info", "timezone": timezone
                ]
            case "/core/info":
                data = [
                    "version": facts.coreVersion, "version_latest": null, "update_available": false,
                    "machine": null, "ip_address": facts.guestAddress, "arch": facts.architecture,
                    "image": facts.image, "boot": true, "port": corePort ?? facts.port,
                    "ssl": coreSSL ?? facts.ssl,
                    "watchdog": false, "audio_input": null, "audio_output": null,
                    "backups_exclude_database": false, "duplicate_log_file": false
                ]
            case "/supervisor/info":
                var info: [String: Any] = [
                    "version": facts.supervisorVersion, "version_latest": null, "update_available": false,
                    "channel": "stable", "version_url": null, "os_update_repo": null,
                    "arch": facts.architecture, "supported": false,
                    "healthy": facts.healthy, "ip_address": facts.gateway, "timezone": timezone,
                    "logging": "info", "debug": false, "debug_block": false, "diagnostics": false,
                    "auto_update": false, "country": country as Any? ?? null,
                    "detect_blocking_io": false, "feature_flags": ["supervisor_v2_api": true]
                ]
                if version == .v1 {
                    info["wait_boot"] = 5
                    info["addons"] = facts.addons.map(\.json)
                    info["addons_repositories"] = facts.addonsRepositories.map(\.json)
                }
                data = info
            case "/os/info":
                data = [
                    "version": facts.operatingSystem, "version_latest": null, "version_pending": null,
                    "update_available": false, "board": null, "boot": null, "data_disk": null,
                    "boot_slots": [String: String]()
                ]
            case "/host/info":
                data = [
                    "agent_version": null, "apparmor_version": null, "chassis": null,
                    "virtualization": "Apple Virtualization", "cpe": null, "deployment": null,
                    "disk_free": facts.diskFree, "disk_total": facts.diskTotal, "disk_used": facts.diskUsed,
                    "disk_life_time": null, "features": [String](), "hostname": facts.hostname,
                    "llmnr_hostname": null, "kernel": null, "operating_system": facts.operatingSystem,
                    "timezone": timezone,
                    "dt_utc": SupervisorTimeEndpoint.formatISO8601(now(), timeZone: .gmt),
                    "dt_synchronized": isTimeSynchronized(),
                    "use_ntp": usesNTP(),
                    "startup_time": null, "boot_timestamp": null, "broadcast_llmnr": null,
                    "broadcast_mdns": null
                ]
            case "/network/info":
                data = [
                    "interfaces": [[String: String]](),
                    "docker": ["interface": "vmnet", "address": facts.subnet,
                               "gateway": facts.gateway, "dns": facts.gateway],
                    "host_internet": null, "supervisor_internet": facts.internetAvailable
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
            NSLog("macha: unable to read Supervisor status")
            return .error(500, "Unable to read Supervisor status")
        }
    }

    private func updateOptions(_ request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil,
              let value = try? JSONSerialization.jsonObject(with: request.body),
              let options = value as? [String: Any],
              options.keys.allSatisfy({ ["timezone", "country", "diagnostics"].contains($0) }) else {
            return .error(400, "Unsupported Supervisor options")
        }
        if let diagnostics = options["diagnostics"] {
            guard let value = diagnostics as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID(),
                  !value.boolValue else {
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
                      code.utf8.allSatisfy({ (65...90).contains($0) }) {
                newCountry = code
            } else {
                return .error(400, "Invalid country")
            }
        }
        let optionsToSave = SupervisorSetup.Options(
            timezone: newTimezone, country: newCountry, corePort: corePort, coreSSL: coreSSL
        )
        do {
            if let directory {
                try SupervisorSetup.saveOptions(optionsToSave, directory: directory)
            }
            timezone = newTimezone
            country = newCountry
            return try Self.success([:])
        } catch {
            NSLog("macha: unable to persist Supervisor options")
            return .error(500, "Unable to update Supervisor options")
        }
    }

    private func updateCoreOptions(_ request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil,
              let value = try? JSONSerialization.jsonObject(with: request.body),
              let options = value as? [String: Any],
              options.keys.allSatisfy({ ["port", "ssl", "refresh_token"].contains($0) }),
              options["refresh_token"] == nil || options["refresh_token"] is NSNull else {
            return .error(400, "Unsupported Core options")
        }
        var newPort = corePort
        if let port = options["port"] {
            guard let value = port as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue == Double(value.intValue), (1...65535).contains(value.intValue) else {
                return .error(400, "Invalid Core port")
            }
            newPort = value.intValue
        }
        var newSSL = coreSSL
        if let ssl = options["ssl"] {
            guard let value = ssl as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                return .error(400, "Invalid Core SSL option")
            }
            newSSL = value.boolValue
        }
        let optionsToSave = SupervisorSetup.Options(
            timezone: timezone, country: country, corePort: newPort, coreSSL: newSSL
        )
        do {
            if let directory {
                try SupervisorSetup.saveOptions(optionsToSave, directory: directory)
            }
            corePort = newPort
            coreSSL = newSSL
            return try Self.success([:])
        } catch {
            NSLog("macha: unable to persist Core options")
            return .error(500, "Unable to update Core options")
        }
    }

    static func hostOperatingSystemString(
        _ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        if version.patchVersion > 0 {
            return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        }
        return "macOS \(version.majorVersion).\(version.minorVersion)"
    }

    private static func success(_ data: [String: Any]) throws -> SupervisorHTTPResponse {
        SupervisorHTTPResponse(status: 200, contentType: "application/json",
                               body: try JSONSerialization.data(withJSONObject: ["result": "ok", "data": data]))
    }
}
