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
    }

    typealias ReadFacts = @Sendable () async throws -> Facts
    private let readFacts: ReadFacts
    private var timezone: String
    private var country: String?
    private var corePort: Int?
    private var coreSSL: Bool?

    init(timezone: String, readFacts: @escaping ReadFacts) {
        self.timezone = timezone
        self.readFacts = readFacts
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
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
                data = [
                    "version": facts.supervisorVersion, "version_latest": null, "update_available": false,
                    "channel": "stable", "arch": facts.architecture, "supported": false,
                    "healthy": facts.healthy, "ip_address": facts.gateway, "timezone": timezone,
                    "logging": "info", "debug": false, "debug_block": false, "diagnostics": false,
                    "auto_update": false, "country": country as Any? ?? null,
                    "detect_blocking_io": false, "feature_flags": ["supervisor_v2_api": false]
                ]
            case "/os/info":
                data = [
                    "version": null, "version_latest": null, "version_pending": null,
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
                    "timezone": timezone, "dt_utc": null, "dt_synchronized": null, "use_ntp": null,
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
            case "/store":
                data = ["addons": [String](), "repositories": [String]()]
            case "/addons":
                data = ["addons": [String]()]
            case "/mounts":
                data = ["mounts": [String](), "default_backup_mount": null]
            case "/ingress/panels":
                data = ["panels": [String: String]()]
            case "/discovery":
                data = ["discovery": [String](), "services": [String: String]()]
            case "/resolution/info":
                data = [
                    "unsupported": ["os", "docker_configuration", "os_agent"],
                    "unhealthy": facts.healthy ? [String]() : ["supervisor"],
                    "issues": [String](), "checks": [String](), "suggestions": [String]()
                ]
            default:
                return .error(503, "Supervisor operation is not available")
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
        timezone = newTimezone
        country = newCountry
        do {
            return try Self.success([:])
        } catch {
            NSLog("macha: unable to encode Supervisor options response")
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
        corePort = newPort
        coreSSL = newSSL
        do {
            return try Self.success([:])
        } catch {
            NSLog("macha: unable to encode Core options response")
            return .error(500, "Unable to update Core options")
        }
    }

    private static func success(_ data: [String: Any]) throws -> SupervisorHTTPResponse {
        SupervisorHTTPResponse(status: 200, contentType: "application/json",
                               body: try JSONSerialization.data(withJSONObject: ["result": "ok", "data": data]))
    }
}
