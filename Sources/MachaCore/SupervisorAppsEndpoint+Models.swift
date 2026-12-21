import Foundation

extension SupervisorAppsEndpoint {
    private static let sensitivePrivileges: Set<String> = [
        "BPF", "CHECKPOINT_RESTORE", "DAC_READ_SEARCH", "NET_ADMIN", "NET_RAW",
        "PERFMON", "SYS_ADMIN", "SYS_MODULE", "SYS_PTRACE", "SYS_RAWIO",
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

    static func state(_ record: SupervisorAppRecord) -> String {
        switch record.state {
        case .running: "started"
        case .starting: "startup"
        case .stopping: "stopping"
        case .stopped: "stopped"
        case .interrupted: "error"
        }
    }

    static func storeModel(
        _ app: App, record: SupervisorAppRecord?,
        version: SupervisorAPIVersion = .v1
    ) -> [String: Any] {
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

    static func statusModel(_ record: SupervisorAppRecord, app: App?) -> [String: Any] {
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
            "auto_update": record.autoUpdate,
        ]
    }

    static func installedModel(
        _ record: SupervisorAppRecord, app: App?,
        version: SupervisorAPIVersion = .v1
    ) -> [String: Any] {
        var value =
            app.map { storeModel($0, record: record, version: version) } ?? [
                "slug": record.slug, "name": record.slug, "description": "",
                "version": record.version, "version_latest": record.version,
                "installed": true, "update_available": false, "available": false,
                "repository": "", "stage": "stable", "detached": true,
                "icon": false, "logo": false,
            ]
        value["state"] = state(record)
        value["detached"] = app == nil
        return value
    }

    func installedDetails(
        _ record: SupervisorAppRecord, app: App?,
        version: SupervisorAPIVersion = .v1
    ) async throws -> [String: Any] {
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
        for key in [
            "host_ipc", "host_uts", "host_dbus", "gpio", "usb",
            "kernel_modules", "devicetree", "udev", "video",
        ] {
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
            let endpoints = try? await ingress.endpoints(for: record)
        {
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

    private func textFile(_ url: URL, missing: String) -> SupervisorHTTPResponse {
        guard let data = try? Self.readFile(url, limit: 1_048_576),
            let value = String(data: data, encoding: .utf8)
        else {
            return SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(missing.utf8))
        }
        return SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(value.utf8))
    }

    func appResource(_ resource: String, app: App?) -> SupervisorHTTPResponse {
        switch resource {
        case "icon", "logo":
            guard let image = app?.file(resource + ".png"),
                let data = try? Self.readFile(image, limit: 10 * 1024 * 1024)
            else {
                return .error(404, "App image not found")
            }
            return SupervisorHTTPResponse(status: 200, contentType: "image/png", body: data)
        case "documentation":
            guard let app else {
                return SupervisorHTTPResponse(
                    status: 200, contentType: "text/plain",
                    body: Data("No documentation available.".utf8))
            }
            return textFile(app.root.appendingPathComponent("DOCS.md"), missing: "No documentation available.")
        case "changelog":
            guard let app else {
                return SupervisorHTTPResponse(
                    status: 200, contentType: "text/plain",
                    body: Data("No changelog available.".utf8))
            }
            return textFile(app.root.appendingPathComponent("CHANGELOG.md"), missing: "No changelog available.")
        default:
            return .error(404, "App resource not found")
        }
    }

    func json(_ value: [String: Any]) throws -> SupervisorHTTPResponse {
        SupervisorHTTPResponse(
            status: 200, contentType: "application/json",
            body: try JSONSerialization.data(withJSONObject: value))
    }

    func validRead(_ request: SupervisorHTTPRequest) -> Bool {
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        return request.method == "GET" && request.range == nil && (request.body.isEmpty || emptyObject)
            && request.upload == nil
    }

    func validEmptyPost(_ request: SupervisorHTTPRequest) -> Bool {
        request.method == "POST" && request.range == nil && request.upload == nil
            && (request.body.isEmpty
                || (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true)
    }

    func validPost(_ request: SupervisorHTTPRequest) -> Bool {
        request.method == "POST" && request.range == nil && request.upload == nil
    }

    static func validSlug(_ slug: String) -> Bool {
        !slug.isEmpty && slug.utf8.count <= 64
            && slug.utf8.allSatisfy {
                (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46
            }
    }

    static func validRepositorySlug(_ slug: String) -> Bool {
        slug.utf8.count == 8 && slug.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func regularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    static func readFile(_ url: URL, limit: Int) throws -> Data {
        guard regularFile(url),
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            let size = (attributes[.size] as? NSNumber)?.intValue, size <= limit
        else {
            throw SupervisorAppsError.invalidRepositoryData
        }
        return try Data(contentsOf: url)
    }

    func validDelete(_ request: SupervisorHTTPRequest) -> Bool {
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        return request.method == "DELETE" && request.range == nil && (request.body.isEmpty || emptyObject)
            && request.upload == nil
    }
}
