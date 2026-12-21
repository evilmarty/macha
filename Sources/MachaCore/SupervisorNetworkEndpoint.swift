import Foundation

actor SupervisorNetworkEndpoint {
    struct WiFiConfig: Equatable, Sendable {
        let mode: String
        let auth: String
        let ssid: String?
        let signal: Int?

        var json: [String: Any] {
            [
                "mode": mode,
                "auth": auth,
                "ssid": ssid ?? NSNull(),
                "signal": signal ?? NSNull(),
            ]
        }

        var v2ConfigJSON: [String: Any] {
            [
                "mode": mode,
                "auth": auth,
                "ssid": ssid ?? NSNull(),
            ]
        }
    }

    struct AccessPoint: Equatable, Sendable {
        let mode: String
        let ssid: String
        let mac: String
        let frequency: Int
        let signal: Int

        var json: [String: Any] {
            [
                "mode": mode,
                "ssid": ssid,
                "mac": mac,
                "frequency": frequency,
                "signal": signal,
            ]
        }
    }

    struct IPConfig: Equatable, Sendable {
        let method: String
        let address: [String]
        let nameservers: [String]
        let gateway: String?
        let ready: Bool
        let routeMetric: Int?

        init(
            method: String, address: [String], nameservers: [String], gateway: String?, ready: Bool,
            routeMetric: Int? = nil
        ) {
            self.method = method
            self.address = address
            self.nameservers = nameservers
            self.gateway = gateway
            self.ready = ready
            self.routeMetric = routeMetric
        }

        func json(includeIPv6Fields: Bool = false) -> [String: Any] {
            var dict: [String: Any] = [
                "method": method,
                "address": address,
                "nameservers": nameservers,
                "gateway": gateway ?? NSNull(),
                "route_metric": routeMetric ?? NSNull(),
                "ready": ready,
            ]
            if includeIPv6Fields {
                dict["addr_gen_mode"] = "default"
                dict["ip6_privacy"] = "default"
            }
            return dict
        }

        var v2StateJSON: [String: Any] {
            [
                "addresses": address,
                "gateway": gateway ?? NSNull(),
                "nameservers": nameservers,
                "ready": ready,
            ]
        }

        func v2ConfigJSON(includeIPv6Fields: Bool = false) -> [String: Any] {
            var dict: [String: Any] = [
                "method": method,
                "addresses": address,
                "gateway": gateway ?? NSNull(),
                "route_metric": routeMetric ?? NSNull(),
                "nameservers": nameservers,
            ]
            if includeIPv6Fields {
                dict["addr_gen_mode"] = "default"
                dict["ip6_privacy"] = "default"
            }
            return dict
        }
    }

    struct Interface: Equatable, Sendable {
        let interface: String
        let type: String
        let enabled: Bool
        let connected: Bool
        let primary: Bool
        let mac: String?
        let ipv4: IPConfig
        let ipv6: IPConfig
        let wifi: WiFiConfig?

        init(
            interface: String,
            type: String,
            enabled: Bool,
            connected: Bool,
            primary: Bool,
            mac: String?,
            ipv4: IPConfig,
            ipv6: IPConfig,
            wifi: WiFiConfig? = nil
        ) {
            self.interface = interface
            self.type = type
            self.enabled = enabled
            self.connected = connected
            self.primary = primary
            self.mac = mac
            self.ipv4 = ipv4
            self.ipv6 = ipv6
            self.wifi = wifi
        }

        var json: [String: Any] {
            [
                "interface": interface,
                "type": type,
                "enabled": enabled,
                "connected": connected,
                "primary": primary,
                "mac": mac ?? "00:00:00:00:00:00",
                "ipv4": ipv4.json(),
                "ipv6": ipv6.json(includeIPv6Fields: true),
                "wifi": wifi?.json ?? NSNull(),
                "vlan": NSNull(),
                "mdns": "default",
                "llmnr": "default",
            ]
        }

        var v2JSON: [String: Any] {
            [
                "name": interface,
                "type": type,
                "mac": mac ?? "00:00:00:00:00:00",
                "path": NSNull(),
                "primary": primary,
                "state": [
                    "connected": connected,
                    "ipv4": ipv4.v2StateJSON,
                    "ipv6": ipv6.v2StateJSON,
                    "wifi": wifi?.json ?? NSNull(),
                ] as [String: Any],
                "config": [
                    "enabled": enabled,
                    "ipv4": ipv4.v2ConfigJSON(),
                    "ipv6": ipv6.v2ConfigJSON(includeIPv6Fields: true),
                    "wifi": wifi?.v2ConfigJSON ?? NSNull(),
                    "mdns": "default",
                    "llmnr": "default",
                ] as [String: Any],
            ]
        }
    }

    struct VirtualNetwork: Equatable, Sendable {
        let interface: String
        let address: String
        let gateway: String
        let dns: String
        let internetAvailable: Bool
    }

    typealias ReadVirtualNetwork = @Sendable () async throws -> VirtualNetwork
    typealias EnumerateInterfaces = @Sendable () -> [Interface]
    typealias ScanAccessPoints = @Sendable (String) throws -> [AccessPoint]

    private let readVirtualNetwork: ReadVirtualNetwork
    private let enumerateInterfaces: EnumerateInterfaces
    private let scanAccessPoints: ScanAccessPoints
    private var cachedInterfaces: [Interface]?

    init(
        status: SupervisorStatusEndpoint,
        enumerateInterfaces: @escaping EnumerateInterfaces = SupervisorNetworkEndpoint.systemInterfaces,
        scanAccessPoints: @escaping ScanAccessPoints = MacOSNetworkProvider.scanAccessPoints
    ) {
        self.readVirtualNetwork = {
            let facts = try await status.currentFacts()
            return VirtualNetwork(
                interface: "vmnet",
                address: facts.subnet,
                gateway: facts.gateway,
                dns: facts.gateway,
                internetAvailable: facts.internetAvailable
            )
        }
        self.enumerateInterfaces = enumerateInterfaces
        self.scanAccessPoints = scanAccessPoints
    }

    init(
        readVirtualNetwork: @escaping ReadVirtualNetwork,
        enumerateInterfaces: @escaping EnumerateInterfaces = SupervisorNetworkEndpoint.systemInterfaces,
        scanAccessPoints: @escaping ScanAccessPoints = MacOSNetworkProvider.scanAccessPoints
    ) {
        self.readVirtualNetwork = readVirtualNetwork
        self.enumerateInterfaces = enumerateInterfaces
        self.scanAccessPoints = scanAccessPoints
    }

    func response(
        to request: SupervisorHTTPRequest,
        version: SupervisorAPIVersion = .v1
    ) async -> SupervisorHTTPResponse {
        guard request.range == nil, request.upload == nil,
            let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil, url.query == nil,
            url.fragment == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid network request")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, parts[0] == "network" else {
            return .error(404, "Not Found")
        }

        if parts == ["network", "info"] {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid network request") }
            return await info(version: version)
        }

        if parts == ["network", "reload"] {
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid network reload request") }
            cachedInterfaces = enumerateInterfaces()
            return json(["result": "ok", "data": [:] as [String: Any]])
        }

        if version == .v1, parts.count >= 4, parts[1] == "interface" {
            let name = parts[2]
            let action = parts[3]
            if parts.count == 4 {
                switch action {
                case "info":
                    guard request.method == "GET" else { return .error(405, "Method not allowed") }
                    guard validEmptyBody(request.body) else { return .error(400, "Invalid interface request") }
                    return interfaceInfo(named: name, version: .v1)
                case "update":
                    guard request.method == "POST" else { return .error(405, "Method not allowed") }
                    return .error(400, "Modifying macOS network interfaces is not supported in macHA")
                case "accesspoints":
                    guard request.method == "GET" else { return .error(405, "Method not allowed") }
                    guard validEmptyBody(request.body) else { return .error(400, "Invalid accesspoints request") }
                    return accessPoints(named: name, version: .v1)
                default:
                    return .error(404, "Not Found")
                }
            }
            if parts.count == 5, action == "vlan" {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                return .error(400, "Creating VLAN interfaces is not supported in macHA")
            }
        }

        if version == .v2, parts.count >= 3, parts[1] == "interfaces" {
            let name = parts[2]
            if parts.count == 3 {
                guard request.method == "GET" else { return .error(405, "Method not allowed") }
                guard validEmptyBody(request.body) else { return .error(400, "Invalid interface request") }
                return interfaceInfo(named: name, version: .v2)
            }
            if parts.count == 4 {
                switch parts[3] {
                case "config":
                    guard request.method == "PUT" else { return .error(405, "Method not allowed") }
                    guard currentInterfaces().contains(where: { $0.interface == name }) else {
                        return .error(404, "Interface \(name) does not exist")
                    }
                    return .error(400, "Modifying macOS network interfaces is not supported in macHA")
                case "accesspoints":
                    guard request.method == "GET" else { return .error(405, "Method not allowed") }
                    guard validEmptyBody(request.body) else { return .error(400, "Invalid accesspoints request") }
                    return accessPoints(named: name, version: .v2)
                default:
                    return .error(404, "Not Found")
                }
            }
        }

        return .error(404, "Not Found")
    }

    func invalidateCache() {
        cachedInterfaces = nil
    }

    private func currentInterfaces() -> [Interface] {
        if let cachedInterfaces { return cachedInterfaces }
        let fresh = enumerateInterfaces()
        cachedInterfaces = fresh
        return fresh
    }

    private func info(version: SupervisorAPIVersion) async -> SupervisorHTTPResponse {
        do {
            let virtual = try await readVirtualNetwork()
            let interfaces = currentInterfaces()
            let hostInternet: Any = interfaces.contains(where: { $0.connected && $0.ipv4.ready })
            return json([
                "result": "ok",
                "data": [
                    "interfaces": interfaces.map { version == .v2 ? $0.v2JSON : $0.json },
                    "docker": [
                        "interface": virtual.interface,
                        "address": virtual.address,
                        "gateway": virtual.gateway,
                        "dns": virtual.dns,
                    ],
                    "host_internet": hostInternet,
                    "supervisor_internet": virtual.internetAvailable,
                ],
            ])
        } catch {
            UnifiedLogging.supervisor.error("unable to read network status")
            return .error(500, "Unable to read network status")
        }
    }

    private func interfaceInfo(named name: String, version: SupervisorAPIVersion) -> SupervisorHTTPResponse {
        guard let match = resolveInterface(named: name, version: version) else {
            return .error(404, "Interface \(name) does not exist")
        }
        return json(["result": "ok", "data": version == .v2 ? match.v2JSON : match.json])
    }

    private func accessPoints(named name: String, version: SupervisorAPIVersion) -> SupervisorHTTPResponse {
        guard let match = resolveInterface(named: name, version: version) else {
            return .error(404, "Interface \(name) does not exist")
        }
        guard match.type == "wireless" else {
            return .error(400, "Interface \(match.interface) is not a wireless interface")
        }
        do {
            let points = try scanAccessPoints(match.interface)
            return json(["result": "ok", "data": ["accesspoints": points.map(\.json)]])
        } catch {
            UnifiedLogging.supervisor.error(
                "unable to scan Wi-Fi access points on \(match.interface, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return .error(500, "Unable to scan Wi-Fi access points on \(match.interface)")
        }
    }

    private func resolveInterface(named name: String, version: SupervisorAPIVersion) -> Interface? {
        let interfaces = currentInterfaces()
        if version == .v1 && name == "default" {
            return interfaces.first(where: \.primary) ?? interfaces.first
        }
        return interfaces.first(where: { $0.interface == name })
    }

    static func systemInterfaces() -> [Interface] {
        MacOSNetworkProvider.systemInterfaces()
    }

    private func validEmptyBody(_ body: Data) -> Bool {
        if body.isEmpty { return true }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return object.isEmpty
    }

    private func json(_ object: [String: Any]) -> SupervisorHTTPResponse {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return .error(500, "Failed to encode response")
        }
        return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: data)
    }
}
