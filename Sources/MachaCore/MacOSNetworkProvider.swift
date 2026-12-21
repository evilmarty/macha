import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

enum MacOSNetworkProvider {
    struct InterfaceSnapshot: Equatable, Sendable {
        let bsdName: String
        let isUp: Bool
        let isRunning: Bool
        let mac: String?
        let ipv4Addresses: [String]
        let ipv6Addresses: [String]
    }

    struct ServiceSnapshot: Equatable, Sendable {
        let serviceID: String
        let bsdName: String
        let type: String
        let enabled: Bool
        let mac: String?
        let linkActive: Bool?
        let ipv4SetupMethod: String?
        let ipv4Addresses: [String]
        let ipv4SubnetMasks: [String]
        let ipv4Router: String?
        let ipv6SetupMethod: String?
        let ipv6Addresses: [String]
        let ipv6PrefixLengths: [Int]
        let ipv6Router: String?
        let dnsServers: [String]
        let wifi: SupervisorNetworkEndpoint.WiFiConfig?
    }

    static func systemInterfaces() -> [SupervisorNetworkEndpoint.Interface] {
        let snapshots = readInterfaceSnapshots()
        guard let preferences = SCPreferencesCreate(nil, "app.macha.supervisor" as CFString, nil),
            let store = SCDynamicStoreCreate(nil, "app.macha.supervisor" as CFString, nil, nil)
        else {
            return fallbackInterfaces(from: snapshots)
        }
        let rawServices: [SCNetworkService]
        if let currentSet = SCNetworkSetCopyCurrent(preferences),
            let setServices = SCNetworkSetCopyServices(currentSet) as? [SCNetworkService]
        {
            rawServices = setServices
        } else if let allServices = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] {
            rawServices = allServices
        } else {
            return fallbackInterfaces(from: snapshots)
        }

        let globalV4 = readDict(store, key: "State:/Network/Global/IPv4")
        let globalV6 = readDict(store, key: "State:/Network/Global/IPv6")
        let primaryServiceID = (globalV4?["PrimaryService"] as? String) ?? (globalV6?["PrimaryService"] as? String)
        let primaryBSDName = (globalV4?["PrimaryInterface"] as? String) ?? (globalV6?["PrimaryInterface"] as? String)

        var services: [ServiceSnapshot] = []
        for service in rawServices {
            guard let serviceID = SCNetworkServiceGetServiceID(service) as String?,
                let scInterface = SCNetworkServiceGetInterface(service),
                let bsdName = SCNetworkInterfaceGetBSDName(scInterface) as String?,
                bsdName.hasPrefix("en"),
                snapshots[bsdName] != nil,
                let rawType = SCNetworkInterfaceGetInterfaceType(scInterface) as String?,
                let mappedType = mapInterfaceType(rawType)
            else {
                continue
            }

            let enabled = SCNetworkServiceGetEnabled(service)
            let mac = (SCNetworkInterfaceGetHardwareAddressString(scInterface) as String?)?.lowercased()
            let linkDict = readDict(store, key: "State:/Network/Interface/\(bsdName)/Link")
            let linkActive = linkDict?["Active"] as? Bool

            let v4Setup = readDict(store, key: "Setup:/Network/Service/\(serviceID)/IPv4")
            let v4State = readDict(store, key: "State:/Network/Service/\(serviceID)/IPv4")
            let v6Setup = readDict(store, key: "Setup:/Network/Service/\(serviceID)/IPv6")
            let v6State = readDict(store, key: "State:/Network/Service/\(serviceID)/IPv6")
            let dnsState =
                readDict(store, key: "State:/Network/Service/\(serviceID)/DNS")
                ?? readDict(store, key: "Setup:/Network/Service/\(serviceID)/DNS")

            let wifi: SupervisorNetworkEndpoint.WiFiConfig? =
                mappedType == "wireless"
                ? readWiFiConfig(interfaceName: bsdName)
                : nil

            services.append(
                ServiceSnapshot(
                    serviceID: serviceID,
                    bsdName: bsdName,
                    type: mappedType,
                    enabled: enabled,
                    mac: mac,
                    linkActive: linkActive,
                    ipv4SetupMethod: v4Setup?["ConfigMethod"] as? String,
                    ipv4Addresses: v4State?["Addresses"] as? [String] ?? [],
                    ipv4SubnetMasks: v4State?["SubnetMasks"] as? [String] ?? [],
                    ipv4Router: v4State?["Router"] as? String,
                    ipv6SetupMethod: v6Setup?["ConfigMethod"] as? String,
                    ipv6Addresses: v6State?["Addresses"] as? [String] ?? [],
                    ipv6PrefixLengths: v6State?["PrefixLength"] as? [Int] ?? [],
                    ipv6Router: v6State?["Router"] as? String,
                    dnsServers: dnsState?["ServerAddresses"] as? [String] ?? [],
                    wifi: wifi
                ))
        }

        if services.isEmpty {
            return fallbackInterfaces(from: snapshots)
        }

        return buildInterfaces(
            services: services,
            ifaddrsSnapshots: snapshots,
            primaryServiceID: primaryServiceID,
            primaryBSDName: primaryBSDName
        )
    }

    static func scanAccessPoints(interfaceName: String) throws -> [SupervisorNetworkEndpoint.AccessPoint] {
        guard let wifiInterface = CWWiFiClient.shared().interface(withName: interfaceName) else {
            return []
        }
        let networks = try wifiInterface.scanForNetworks(withName: nil)
        return mapAccessPoints(networks)
    }

    static func buildInterfaces(
        services: [ServiceSnapshot],
        ifaddrsSnapshots: [String: InterfaceSnapshot],
        primaryServiceID: String?,
        primaryBSDName: String?
    ) -> [SupervisorNetworkEndpoint.Interface] {
        // Deduplicate by BSD name, preferring enabled and primary services if multiple services share one device.
        var selectedByBSD: [String: ServiceSnapshot] = [:]
        for service in services {
            if let existing = selectedByBSD[service.bsdName] {
                let newIsPrimary = service.serviceID == primaryServiceID
                let existingIsPrimary = existing.serviceID == primaryServiceID
                if newIsPrimary && !existingIsPrimary {
                    selectedByBSD[service.bsdName] = service
                } else if !existingIsPrimary && service.enabled && !existing.enabled {
                    selectedByBSD[service.bsdName] = service
                }
            } else {
                selectedByBSD[service.bsdName] = service
            }
        }

        let resolvedPrimaryBSD: String? = {
            if let primaryServiceID,
                let match = selectedByBSD.values.first(where: { $0.serviceID == primaryServiceID })
            {
                return match.bsdName
            }
            if let primaryBSDName, selectedByBSD[primaryBSDName] != nil {
                return primaryBSDName
            }
            return selectedByBSD.values
                .sorted { $0.bsdName < $1.bsdName }
                .first(where: { service in
                    let snap = ifaddrsSnapshots[service.bsdName]
                    let connected = service.linkActive ?? (snap.map { $0.isUp && $0.isRunning } ?? false)
                    let hasV4 = !service.ipv4Addresses.isEmpty || !(snap?.ipv4Addresses.isEmpty ?? true)
                    return service.enabled && connected && hasV4
                })?.bsdName
        }()

        let sortedServices = selectedByBSD.values.sorted { lhs, rhs in
            if lhs.bsdName == resolvedPrimaryBSD { return true }
            if rhs.bsdName == resolvedPrimaryBSD { return false }
            return lhs.bsdName < rhs.bsdName
        }

        return sortedServices.map { service in
            let snap = ifaddrsSnapshots[service.bsdName]
            let connected: Bool
            if !service.enabled {
                connected = false
            } else if let linkActive = service.linkActive {
                connected = linkActive
            } else {
                connected = snap.map { $0.isUp && $0.isRunning } ?? false
            }

            let v4Addresses: [String] = {
                if !service.ipv4Addresses.isEmpty {
                    return zip(service.ipv4Addresses, service.ipv4SubnetMasks).map { addr, mask in
                        ipv4CIDR(address: addr, netmask: mask)
                    }
                        + (service.ipv4Addresses.count > service.ipv4SubnetMasks.count
                            ? service.ipv4Addresses.dropFirst(service.ipv4SubnetMasks.count).map { "\($0)/32" }
                            : [])
                }
                return connected ? (snap?.ipv4Addresses ?? []) : []
            }()

            let v6Addresses: [String] = {
                if !service.ipv6Addresses.isEmpty {
                    return service.ipv6Addresses.enumerated().map { index, addr in
                        let prefix = index < service.ipv6PrefixLengths.count ? service.ipv6PrefixLengths[index] : 64
                        return "\(addr)/\(prefix)"
                    }
                }
                return connected ? (snap?.ipv6Addresses ?? []) : []
            }()

            let (v4DNS, v6DNS) = splitNameservers(service.dnsServers)
            let v4Method = mapIPv4Method(
                service.ipv4SetupMethod, enabled: service.enabled, hasAddresses: !v4Addresses.isEmpty)
            let v6Method = mapIPv6Method(
                service.ipv6SetupMethod, enabled: service.enabled, hasAddresses: !v6Addresses.isEmpty)

            return SupervisorNetworkEndpoint.Interface(
                interface: service.bsdName,
                type: service.type,
                enabled: service.enabled,
                connected: connected,
                primary: service.bsdName == resolvedPrimaryBSD,
                mac: service.mac ?? snap?.mac,
                ipv4: .init(
                    method: v4Method,
                    address: v4Addresses,
                    nameservers: v4DNS,
                    gateway: connected ? service.ipv4Router : nil,
                    ready: connected && !v4Addresses.isEmpty
                ),
                ipv6: .init(
                    method: v6Method,
                    address: v6Addresses,
                    nameservers: v6DNS,
                    gateway: connected ? service.ipv6Router : nil,
                    ready: connected && !v6Addresses.isEmpty
                ),
                wifi: connected ? service.wifi : nil
            )
        }
    }

    static func mapInterfaceType(_ scType: String) -> String? {
        if scType == (kSCNetworkInterfaceTypeIEEE80211 as String) {
            return "wireless"
        }
        if scType == (kSCNetworkInterfaceTypeEthernet as String) {
            return "ethernet"
        }
        return nil
    }

    static func mapIPv4Method(_ configMethod: String?, enabled: Bool, hasAddresses: Bool) -> String {
        guard enabled else { return "disabled" }
        switch configMethod?.lowercased() {
        case "manual":
            return "static"
        case "dhcp", "inform", "bootp", "automatic", "ppp":
            return "auto"
        case "off", "none":
            return "disabled"
        default:
            return hasAddresses ? "auto" : "disabled"
        }
    }

    static func mapIPv6Method(_ configMethod: String?, enabled: Bool, hasAddresses: Bool) -> String {
        guard enabled else { return "disabled" }
        switch configMethod?.lowercased() {
        case "manual":
            return "static"
        case "automatic", "routeradvertisement", "linklocal":
            return "auto"
        case "off", "none":
            return "disabled"
        default:
            return hasAddresses ? "auto" : "disabled"
        }
    }

    static func ipv4CIDR(address: String, netmask: String) -> String {
        var addr = in_addr()
        guard inet_pton(AF_INET, netmask, &addr) == 1 else {
            return "\(address)/32"
        }
        return "\(address)/\(addr.s_addr.nonzeroBitCount)"
    }

    static func splitNameservers(_ servers: [String]) -> (ipv4: [String], ipv6: [String]) {
        var ipv4: [String] = []
        var ipv6: [String] = []
        for server in servers {
            var v4 = in_addr()
            var v6 = in6_addr()
            if inet_pton(AF_INET, server, &v4) == 1 {
                if !ipv4.contains(server) { ipv4.append(server) }
            } else if inet_pton(AF_INET6, server, &v6) == 1 {
                if !ipv6.contains(server) { ipv6.append(server) }
            }
        }
        return (ipv4, ipv6)
    }

    static func rssiToSignal(_ rssi: Int) -> Int {
        guard rssi < 0 else { return 0 }
        return min(100, max(0, 2 * (rssi + 100)))
    }

    static func mapWiFiSecurity(_ security: CWSecurity) -> String {
        switch security {
        case .none:
            return "open"
        case .WEP:
            return "wep"
        default:
            return "wpa-psk"
        }
    }

    static func mapWiFiMode(_ mode: CWInterfaceMode) -> String {
        switch mode {
        case .IBSS:
            return "adhoc"
        case .hostAP:
            return "mesh"
        default:
            return "infrastructure"
        }
    }

    static func channelFrequencyMHz(channelNumber: Int, band: CWChannelBand) -> Int {
        switch band {
        case .band2GHz:
            if channelNumber == 14 { return 2484 }
            return 2407 + channelNumber * 5
        case .band5GHz:
            return 5000 + channelNumber * 5
        case .band6GHz:
            return 5950 + channelNumber * 5
        default:
            return 0
        }
    }

    private static func readWiFiConfig(interfaceName: String) -> SupervisorNetworkEndpoint.WiFiConfig? {
        guard let wifi = CWWiFiClient.shared().interface(withName: interfaceName),
            wifi.powerOn(),
            wifi.interfaceMode() != .none
        else {
            return nil
        }
        let rssi = wifi.rssiValue()
        return SupervisorNetworkEndpoint.WiFiConfig(
            mode: mapWiFiMode(wifi.interfaceMode()),
            auth: mapWiFiSecurity(wifi.security()),
            ssid: wifi.ssid(),
            signal: rssi < 0 ? rssiToSignal(rssi) : nil
        )
    }

    private static func mapAccessPoints(_ networks: Set<CWNetwork>) -> [SupervisorNetworkEndpoint.AccessPoint] {
        var seen = Set<String>()
        var result: [SupervisorNetworkEndpoint.AccessPoint] = []
        let sorted = networks.sorted { $0.rssiValue > $1.rssiValue }
        for network in sorted {
            let ssid = network.ssid ?? ""
            let mac = (network.bssid ?? "00:00:00:00:00:00").lowercased()
            let key = "\(ssid)|\(mac)|\(network.wlanChannel?.channelNumber ?? 0)"
            guard seen.insert(key).inserted else { continue }
            let frequency: Int
            if let channel = network.wlanChannel {
                frequency = channelFrequencyMHz(channelNumber: channel.channelNumber, band: channel.channelBand)
            } else {
                frequency = 0
            }
            result.append(
                .init(
                    mode: network.ibss ? "adhoc" : "infrastructure",
                    ssid: ssid,
                    mac: mac,
                    frequency: frequency,
                    signal: rssiToSignal(network.rssiValue)
                ))
        }
        return result
    }

    private static func readDict(_ store: SCDynamicStore, key: String) -> [String: Any]? {
        SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
    }

    private static func fallbackInterfaces(
        from snapshots: [String: InterfaceSnapshot]
    ) -> [SupervisorNetworkEndpoint.Interface] {
        let sortedNames = snapshots.keys.sorted()
        let primaryName =
            sortedNames.first(where: { name in
                guard let snap = snapshots[name] else { return false }
                return snap.isUp && snap.isRunning && !snap.ipv4Addresses.isEmpty
            })
            ?? sortedNames.first(where: { snap in
                guard let s = snapshots[snap] else { return false }
                return s.isUp && s.isRunning
            })

        return sortedNames.compactMap { name in
            guard let snap = snapshots[name] else { return nil }
            let connected = snap.isUp && snap.isRunning
            let hasV4 = !snap.ipv4Addresses.isEmpty
            let hasV6 = !snap.ipv6Addresses.isEmpty
            return SupervisorNetworkEndpoint.Interface(
                interface: name,
                type: "ethernet",
                enabled: snap.isUp,
                connected: connected,
                primary: name == primaryName,
                mac: snap.mac,
                ipv4: .init(
                    method: hasV4 ? "auto" : "disabled",
                    address: snap.ipv4Addresses,
                    nameservers: [],
                    gateway: nil,
                    ready: connected && hasV4
                ),
                ipv6: .init(
                    method: hasV6 ? "auto" : "disabled",
                    address: snap.ipv6Addresses,
                    nameservers: [],
                    gateway: nil,
                    ready: connected && hasV6
                )
            )
        }
    }

    private static func readInterfaceSnapshots() -> [String: InterfaceSnapshot] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [:] }
        defer { freeifaddrs(head) }

        struct Builder {
            var isUp = false
            var isRunning = false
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
            if flags & IFF_UP != 0 { builder.isUp = true }
            if flags & IFF_RUNNING != 0 { builder.isRunning = true }

            if let addr = value.ifa_addr {
                let family = Int32(addr.pointee.sa_family)
                if family == AF_LINK, builder.mac == nil {
                    builder.mac = extractMAC(from: addr)
                } else if family == AF_INET,
                    let ip = numericAddress(addr, length: socklen_t(MemoryLayout<sockaddr_in>.size))
                {
                    let prefix = value.ifa_netmask.map(ipv4PrefixLength) ?? 32
                    let cidr = "\(ip)/\(prefix)"
                    if !builder.ipv4.contains(cidr) { builder.ipv4.append(cidr) }
                } else if family == AF_INET6,
                    let ip = numericAddress(addr, length: socklen_t(MemoryLayout<sockaddr_in6>.size))
                {
                    let cleanIP = ip.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ip
                    let prefix = value.ifa_netmask.map(ipv6PrefixLength) ?? 128
                    let cidr = "\(cleanIP)/\(prefix)"
                    if !builder.ipv6.contains(cidr) { builder.ipv6.append(cidr) }
                }
            }
            builders[name] = builder
        }

        return Dictionary(
            uniqueKeysWithValues: builders.map { name, b in
                (
                    name,
                    InterfaceSnapshot(
                        bsdName: name,
                        isUp: b.isUp,
                        isRunning: b.isRunning,
                        mac: b.mac,
                        ipv4Addresses: b.ipv4,
                        ipv6Addresses: b.ipv6
                    )
                )
            })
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
}

final class MacOSNetworkChangeObserver: @unchecked Sendable {
    static let watchedPatterns: [String] = [
        "State:/Network/Global/(IPv4|IPv6|DNS)",
        "State:/Network/Interface/[^/]+/(Link|AirPort)",
        "(State|Setup):/Network/Service/[^/]+/(IPv4|IPv6|DNS)",
    ]

    private final class CallbackBox: @unchecked Sendable {
        let onChange: @Sendable () -> Void
        init(_ onChange: @escaping @Sendable () -> Void) {
            self.onChange = onChange
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.macha.network-observer")
    private var store: SCDynamicStore?

    init?(onChange: @escaping @Sendable () -> Void) {
        let box = CallbackBox(onChange)
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { ptr in
                UnsafeRawPointer(Unmanaged<CallbackBox>.fromOpaque(ptr).retain().toOpaque())
            },
            release: { ptr in
                Unmanaged<CallbackBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )
        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
            box.onChange()
        }
        guard let store = SCDynamicStoreCreate(nil, "app.macha.network-observer" as CFString, callback, &context),
            SCDynamicStoreSetNotificationKeys(store, nil, Self.watchedPatterns as CFArray),
            SCDynamicStoreSetDispatchQueue(store, queue)
        else {
            return nil
        }
        self.store = store
    }

    func stop() {
        let activeStore: SCDynamicStore? = lock.withLock {
            let current = store
            store = nil
            return current
        }
        if let activeStore {
            SCDynamicStoreSetDispatchQueue(activeStore, nil)
        }
    }

    deinit {
        stop()
    }
}
