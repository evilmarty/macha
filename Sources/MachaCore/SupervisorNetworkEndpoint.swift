import Darwin
import Foundation

actor SupervisorNetworkEndpoint {
    struct IPConfig: Equatable, Sendable {
        let method: String
        let address: [String]
        let nameservers: [String]
        let gateway: String?
        let ready: Bool
        let routeMetric: Int?

        init(method: String, address: [String], nameservers: [String], gateway: String?, ready: Bool,
             routeMetric: Int? = nil) {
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
                "ready": ready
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
                "ready": ready
            ]
        }

        func v2ConfigJSON(includeIPv6Fields: Bool = false) -> [String: Any] {
            var dict: [String: Any] = [
                "method": method,
                "addresses": address,
                "gateway": gateway ?? NSNull(),
                "route_metric": routeMetric ?? NSNull(),
                "nameservers": nameservers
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
                "wifi": NSNull(),
                "vlan": NSNull(),
                "mdns": "default",
                "llmnr": "default"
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
                    "wifi": NSNull()
                ] as [String: Any],
                "config": [
                    "enabled": enabled,
                    "ipv4": ipv4.v2ConfigJSON(),
                    "ipv6": ipv6.v2ConfigJSON(includeIPv6Fields: true),
                    "wifi": NSNull(),
                    "mdns": "default",
                    "llmnr": "default"
                ] as [String: Any]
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

    private let readVirtualNetwork: ReadVirtualNetwork
    private let enumerateInterfaces: EnumerateInterfaces
    private var cachedInterfaces: [Interface]?

    init(
        status: SupervisorStatusEndpoint,
        enumerateInterfaces: @escaping EnumerateInterfaces = SupervisorNetworkEndpoint.systemInterfaces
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
    }

    init(
        readVirtualNetwork: @escaping ReadVirtualNetwork,
        enumerateInterfaces: @escaping EnumerateInterfaces = SupervisorNetworkEndpoint.systemInterfaces
    ) {
        self.readVirtualNetwork = readVirtualNetwork
        self.enumerateInterfaces = enumerateInterfaces
    }

    func response(to request: SupervisorHTTPRequest,
                  version: SupervisorAPIVersion = .v1) async -> SupervisorHTTPResponse {
        guard request.range == nil, request.upload == nil,
              let url = URLComponents(string: request.target),
              url.scheme == nil, url.host == nil, url.query == nil,
              url.fragment == nil, url.percentEncodedPath == url.path else {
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
                    return .error(400, "Modifying macOS network interfaces is not supported in macha")
                case "accesspoints":
                    guard request.method == "GET" else { return .error(405, "Method not allowed") }
                    return .error(400, "Scanning Wi-Fi access points is not supported in macha")
                default:
                    return .error(404, "Not Found")
                }
            }
            if parts.count == 5, action == "vlan" {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                return .error(400, "Creating VLAN interfaces is not supported in macha")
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
                    return .error(400, "Modifying macOS network interfaces is not supported in macha")
                case "accesspoints":
                    guard request.method == "GET" else { return .error(405, "Method not allowed") }
                    return .error(400, "Scanning Wi-Fi access points is not supported in macha")
                default:
                    return .error(404, "Not Found")
                }
            }
        }

        return .error(404, "Not Found")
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
                        "dns": virtual.dns
                    ],
                    "host_internet": hostInternet,
                    "supervisor_internet": virtual.internetAvailable
                ]
            ])
        } catch {
            NSLog("macha: unable to read network status")
            return .error(500, "Unable to read network status")
        }
    }

    private func interfaceInfo(named name: String, version: SupervisorAPIVersion) -> SupervisorHTTPResponse {
        let interfaces = currentInterfaces()
        let match: Interface?
        if version == .v1 && name == "default" {
            match = interfaces.first(where: \.primary) ?? interfaces.first
        } else {
            match = interfaces.first(where: { $0.interface == name })
        }
        guard let match else {
            return .error(404, "Interface \(name) does not exist")
        }
        return json(["result": "ok", "data": version == .v2 ? match.v2JSON : match.json])
    }

    static func systemInterfaces() -> [Interface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [] }
        defer { freeifaddrs(head) }

        struct Builder {
            var enabled = false
            var connected = false
            var mac: String?
            var ipv4: [String] = []
            var ipv6: [String] = []
        }

        var builders: [String: Builder] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let value = entry.pointee
            let name = String(cString: value.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let flags = Int32(value.ifa_flags)
            guard flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0 else { continue }

            var builder = builders[name] ?? Builder()
            if flags & IFF_UP != 0 { builder.enabled = true }
            if flags & IFF_UP != 0 && flags & IFF_RUNNING != 0 { builder.connected = true }

            if let addr = value.ifa_addr {
                let family = Int32(addr.pointee.sa_family)
                if family == AF_LINK, builder.mac == nil {
                    builder.mac = extractMAC(from: addr)
                } else if family == AF_INET,
                          let ip = numericAddress(addr, length: socklen_t(MemoryLayout<sockaddr_in>.size)) {
                    let prefix = value.ifa_netmask.map(ipv4PrefixLength) ?? 32
                    let cidr = "\(ip)/\(prefix)"
                    if !builder.ipv4.contains(cidr) { builder.ipv4.append(cidr) }
                } else if family == AF_INET6,
                          let ip = numericAddress(addr, length: socklen_t(MemoryLayout<sockaddr_in6>.size)) {
                    let cleanIP = ip.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ip
                    let prefix = value.ifa_netmask.map(ipv6PrefixLength) ?? 128
                    let cidr = "\(cleanIP)/\(prefix)"
                    if !builder.ipv6.contains(cidr) { builder.ipv6.append(cidr) }
                }
            }
            builders[name] = builder
        }

        let sortedNames = builders.keys.sorted()
        let primaryName = sortedNames.first(where: { name in
            guard let b = builders[name] else { return false }
            return b.connected && !b.ipv4.isEmpty
        }) ?? sortedNames.first(where: { builders[$0]?.connected == true })

        return sortedNames.compactMap { name in
            guard let b = builders[name] else { return nil }
            let hasV4 = !b.ipv4.isEmpty
            let hasV6 = !b.ipv6.isEmpty
            return Interface(
                interface: name,
                type: "ethernet",
                enabled: b.enabled,
                connected: b.connected,
                primary: name == primaryName,
                mac: b.mac,
                ipv4: IPConfig(
                    method: hasV4 ? "auto" : "disabled",
                    address: b.ipv4,
                    nameservers: [],
                    gateway: nil,
                    ready: b.connected && hasV4
                ),
                ipv6: IPConfig(
                    method: hasV6 ? "auto" : "disabled",
                    address: b.ipv6,
                    nameservers: [],
                    gateway: nil,
                    ready: b.connected && hasV6
                )
            )
        }
    }

    private static func numericAddress(_ addr: UnsafeMutablePointer<sockaddr>, length: socklen_t) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(addr, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func extractMAC(from addr: UnsafeMutablePointer<sockaddr>) -> String? {
        let dl = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_dl.self)
        let alen = Int(dl.pointee.sdl_alen)
        guard alen == 6 else { return nil }
        let nlen = Int(dl.pointee.sdl_nlen)
        return withUnsafePointer(to: dl.pointee.sdl_data) { ptr in
            let bytes = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self).advanced(by: nlen)
            return (0..<alen).map { String(format: "%02x", bytes[$0]) }.joined(separator: ":")
        }
    }

    private static func ipv4PrefixLength(_ mask: UnsafeMutablePointer<sockaddr>) -> Int {
        let sin = UnsafeRawPointer(mask).assumingMemoryBound(to: sockaddr_in.self).pointee
        return sin.sin_addr.s_addr.nonzeroBitCount
    }

    private static func ipv6PrefixLength(_ mask: UnsafeMutablePointer<sockaddr>) -> Int {
        var sin6 = UnsafeRawPointer(mask).assumingMemoryBound(to: sockaddr_in6.self).pointee
        return withUnsafeBytes(of: &sin6.sin6_addr) { raw in
            raw.reduce(0) { $0 + $1.nonzeroBitCount }
        }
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
