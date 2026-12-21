import Darwin
import Foundation

enum MDNSRelayError: LocalizedError {
    case system(String, Int32)
    case missingGateway
    case missingLAN
    case missingPacketInfo

    var errorDescription: String? {
        switch self {
        case .system(let operation, let code): "\(operation): \(String(cString: strerror(code)))"
        case .missingGateway: "The Core virtual network interface is unavailable."
        case .missingLAN: "No active local network interface supports mDNS multicast."
        case .missingPacketInfo: "macOS did not identify the interface receiving an mDNS packet."
        }
    }
}

private struct MDNSInterface {
    let index: UInt32
    let address: in_addr
}

enum MDNSDirection: Equatable {
    case guestQuery
    case lanResponse
    case ignore
}

func mdnsDirection(
    index: UInt32, gateway: UInt32, lan: Set<UInt32>, senderIsGuest: Bool,
    senderPort: UInt16, multicastDestination: Bool, response: Bool
) -> MDNSDirection {
    guard senderPort == 5353, multicastDestination else { return .ignore }
    if index == gateway, senderIsGuest, !response { return .guestQuery }
    if lan.contains(index), response { return .lanResponse }
    return .ignore
}

func mdnsIPv6LANResponse(
    index: UInt32, lan: Set<UInt32>, senderPort: UInt16,
    multicastDestination: Bool, response: Bool
) -> Bool {
    lan.contains(index) && senderPort == 5353 && multicastDestination && response
}

func mdnsIPv6LANEligible(name: String, flags: Int32, address: in6_addr) -> Bool {
    let bytes = withUnsafeBytes(of: address) { Array($0) }
    return name.hasPrefix("en") && flags & IFF_UP != 0 && flags & IFF_RUNNING != 0
        && flags & IFF_MULTICAST != 0 && flags & IFF_POINTOPOINT == 0
        && bytes.contains(where: { $0 != 0 }) && bytes[0] != 0xff
}

struct MDNSLoopGuard {
    private struct Key: Hashable {
        let hash: Int
        let index: UInt32
    }

    private var sent: [Key: TimeInterval] = [:]

    private func key(_ packet: Data, index: UInt32) -> Key {
        var hasher = Hasher()
        hasher.combine(packet)
        return Key(hash: hasher.finalize(), index: index)
    }

    mutating func isEcho(_ packet: Data, index: UInt32, now: TimeInterval) -> Bool {
        sent = sent.filter { now - $0.value < 2 }
        return sent[key(packet, index: index)] != nil
    }

    mutating func record(_ packet: Data, index: UInt32, now: TimeInterval) {
        if sent.count >= 512, let oldest = sent.min(by: { $0.value < $1.value })?.key {
            sent.removeValue(forKey: oldest)
        }
        sent[key(packet, index: index)] = now
    }
}

func multicastMDNSQuestions(_ packet: Data) -> Data? {
    var bytes = [UInt8](packet)
    guard bytes.count >= 12, bytes[2] & 0x80 == 0 else { return nil }
    let count = Int(bytes[4]) << 8 | Int(bytes[5])
    var offset = 12
    for _ in 0..<count {
        while true {
            guard offset < bytes.count else { return nil }
            let length = Int(bytes[offset])
            offset += 1
            if length == 0 { break }
            if length & 0xc0 == 0xc0 {
                guard offset < bytes.count else { return nil }
                let pointer = (length & 0x3f) << 8 | Int(bytes[offset])
                guard pointer < bytes.count else { return nil }
                offset += 1
                break
            }
            guard length & 0xc0 == 0, offset + length <= bytes.count else { return nil }
            offset += length
        }
        guard offset + 4 <= bytes.count else { return nil }
        bytes[offset + 2] &= 0x7f
        offset += 4
    }
    return Data(bytes)
}

struct MDNSLocalService: Sendable, Equatable {
    let instanceName: String
    let serviceType: String
    let hostName: String
    let ipv4: String
    let port: UInt16
    let txtRecords: [String: String]

    var fullInstanceName: String {
        "\(instanceName).\(serviceType)"
    }
}

func mdnsEncodeDNSName(_ name: String) -> Data {
    var out = Data()
    for label in name.split(separator: ".", omittingEmptySubsequences: true) {
        let bytes = Array(label.utf8)
        guard !bytes.isEmpty, bytes.count <= 63 else { continue }
        out.append(UInt8(bytes.count))
        out.append(contentsOf: bytes)
    }
    out.append(0)
    return out
}

func mdnsEncodeLocalServiceAnnouncement(_ service: MDNSLocalService, ttl: UInt32 = 120) -> Data {
    var ip = in_addr()
    let hasIPv4 = inet_pton(AF_INET, service.ipv4, &ip) == 1
    let answerCount: UInt16 = hasIPv4 ? 4 : 3

    var packet = Data()
    func appendUInt16(_ value: UInt16) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { packet.append(contentsOf: $0) }
    }
    func appendUInt32(_ value: UInt32) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { packet.append(contentsOf: $0) }
    }
    func appendRecord(name: String, type: UInt16, recordClass: UInt16, ttl: UInt32, rdata: Data) {
        packet.append(mdnsEncodeDNSName(name))
        appendUInt16(type)
        appendUInt16(recordClass)
        appendUInt32(ttl)
        appendUInt16(UInt16(rdata.count))
        packet.append(rdata)
    }

    // DNS header: ID=0, QR=1|AA=1 (0x8400), QDCOUNT=0, ANCOUNT=answerCount, NSCOUNT=0, ARCOUNT=0
    appendUInt16(0)
    appendUInt16(0x8400)
    appendUInt16(0)
    appendUInt16(answerCount)
    appendUInt16(0)
    appendUInt16(0)

    // PTR: _esphomelib._tcp.local -> <instance>._esphomelib._tcp.local
    appendRecord(
        name: service.serviceType,
        type: 12,
        recordClass: 0x0001,
        ttl: ttl,
        rdata: mdnsEncodeDNSName(service.fullInstanceName)
    )

    // SRV: <instance>._esphomelib._tcp.local -> priority=0, weight=0, port, target=<hostName>
    var srvData = Data()
    var zero: UInt16 = 0
    var portBE = service.port.bigEndian
    withUnsafeBytes(of: &zero) { srvData.append(contentsOf: $0) }
    withUnsafeBytes(of: &zero) { srvData.append(contentsOf: $0) }
    withUnsafeBytes(of: &portBE) { srvData.append(contentsOf: $0) }
    srvData.append(mdnsEncodeDNSName(service.hostName))
    appendRecord(
        name: service.fullInstanceName,
        type: 33,
        recordClass: 0x8001,
        ttl: ttl,
        rdata: srvData
    )

    // TXT: <instance>._esphomelib._tcp.local
    var txtData = Data()
    for (key, value) in service.txtRecords.sorted(by: { $0.key < $1.key }) {
        let entry = Array("\(key)=\(value)".utf8)
        guard entry.count <= 255 else { continue }
        txtData.append(UInt8(entry.count))
        txtData.append(contentsOf: entry)
    }
    if txtData.isEmpty {
        txtData.append(0)
    }
    appendRecord(
        name: service.fullInstanceName,
        type: 16,
        recordClass: 0x8001,
        ttl: ttl,
        rdata: txtData
    )

    // A: <hostName> -> ipv4
    if hasIPv4 {
        let ipData = withUnsafeBytes(of: &ip) { Data($0) }
        appendRecord(
            name: service.hostName,
            type: 1,
            recordClass: 0x8001,
            ttl: ttl,
            rdata: ipData
        )
    }

    return packet
}

func mdnsQueryMatchesLocalService(_ packet: Data, service: MDNSLocalService) -> Bool {
    guard packet.count >= 12, packet[2] & 0x80 == 0 else { return false }
    let questionCount = Int(packet[4]) << 8 | Int(packet[5])
    guard questionCount > 0 else { return false }

    let targets: Set<String> = [
        "_services._dns-sd._udp.local",
        service.serviceType.lowercased(),
        service.fullInstanceName.lowercased(),
        service.hostName.lowercased(),
    ]

    var offset = 12
    for _ in 0..<questionCount {
        guard let (name, nextOffset) = mdnsReadDNSName(in: packet, from: offset),
            nextOffset + 4 <= packet.count
        else {
            return false
        }
        if targets.contains(name.lowercased()) {
            return true
        }
        offset = nextOffset + 4
    }
    return false
}

private func mdnsReadDNSName(in packet: Data, from start: Int) -> (String, Int)? {
    var labels: [String] = []
    var cursor = start
    var jumped = false
    var nextOffset = start
    var steps = 0

    while cursor < packet.count {
        steps += 1
        guard steps <= 128 else { return nil }
        let length = Int(packet[cursor])
        if length == 0 {
            if !jumped { nextOffset = cursor + 1 }
            return (labels.joined(separator: "."), nextOffset)
        }
        if length & 0xC0 == 0xC0 {
            guard cursor + 1 < packet.count else { return nil }
            let pointer = ((length & 0x3F) << 8) | Int(packet[cursor + 1])
            guard pointer < packet.count else { return nil }
            if !jumped {
                nextOffset = cursor + 2
                jumped = true
            }
            cursor = pointer
            continue
        }
        guard length & 0xC0 == 0, cursor + 1 + length <= packet.count else { return nil }
        let slice = packet[(cursor + 1)..<(cursor + 1 + length)]
        labels.append(String(decoding: slice, as: UTF8.self))
        cursor += 1 + length
    }
    return nil
}

final class MDNSRelay: @unchecked Sendable {
    private static let port: UInt16 = 5353
    private let queue = DispatchQueue(label: "app.macha.mdns-relay")
    private let fd: Int32
    private let guest: in_addr
    private let gateway: MDNSInterface
    private let lan: [MDNSInterface]
    private let lanIndices: Set<UInt32>
    private let group: in_addr
    private let onFailure: @Sendable (String) -> Void
    private var source: DispatchSourceRead!
    private let lanIPv6: [UInt32]
    private let lanIPv6Indices: Set<UInt32>
    private let groupIPv6: in6_addr
    private var fdIPv6: Int32?
    private var sourceIPv6: DispatchSourceRead?
    private var openSources: Int
    private var stopping = false
    private var closed = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var loopGuard = MDNSLoopGuard()
    private var localService: MDNSLocalService?

    init(gateway: String, guest: String, onFailure: @escaping @Sendable (String) -> Void) throws {
        var guestAddress = in_addr()
        var gatewayAddress = in_addr()
        var groupAddress = in_addr()
        var groupIPv6Address = in6_addr()
        guard inet_pton(AF_INET, guest, &guestAddress) == 1,
            inet_pton(AF_INET, gateway, &gatewayAddress) == 1,
            inet_pton(AF_INET, "224.0.0.251", &groupAddress) == 1,
            inet_pton(AF_INET6, "ff02::fb", &groupIPv6Address) == 1
        else {
            throw MDNSRelayError.system("Invalid mDNS address", EINVAL)
        }
        let interfaces = try Self.interfaces(gateway: gatewayAddress)
        self.guest = guestAddress
        self.gateway = interfaces.gateway
        self.lan = interfaces.lan
        self.lanIndices = Set(interfaces.lan.map(\.index))
        self.group = groupAddress
        self.lanIPv6 = interfaces.lanIPv6
        self.lanIPv6Indices = Set(interfaces.lanIPv6)
        self.groupIPv6 = groupIPv6Address
        self.onFailure = onFailure
        let socketFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socketFD >= 0 else { throw MDNSRelayError.system("Could not create mDNS socket", errno) }
        do {
            try Self.configure(socketFD, group: groupAddress, interfaces: [interfaces.gateway] + interfaces.lan)
        } catch {
            Darwin.close(socketFD)
            throw error
        }
        var ipv6FD: Int32?
        var ipv6Error: Error?
        if !interfaces.lanIPv6.isEmpty {
            do {
                ipv6FD = try Self.configureIPv6(group: groupIPv6Address, interfaces: interfaces.lanIPv6)
            } catch {
                ipv6Error = error
            }
        }
        if interfaces.lan.isEmpty && ipv6FD == nil {
            Darwin.close(socketFD)
            throw ipv6Error ?? MDNSRelayError.missingLAN
        }
        fd = socketFD
        fdIPv6 = ipv6FD
        openSources = ipv6FD == nil ? 1 : 2
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.receive() }
        source.setCancelHandler { [weak self, socketFD] in
            Darwin.close(socketFD)
            self?.sourceClosed()
        }
        source.resume()
        if let ipv6FD {
            let ipv6Source = DispatchSource.makeReadSource(fileDescriptor: ipv6FD, queue: queue)
            ipv6Source.setEventHandler { [weak self] in self?.receiveIPv6() }
            ipv6Source.setCancelHandler { [weak self, ipv6FD] in
                Darwin.close(ipv6FD)
                self?.sourceClosed()
            }
            sourceIPv6 = ipv6Source
            ipv6Source.resume()
        }
        if let ipv6Error {
            onFailure("IPv6 mDNS is unavailable: \(ipv6Error.localizedDescription)")
        }
    }

    func publishLocalService(_ service: MDNSLocalService) {
        queue.async { [self] in
            guard !stopping else { return }
            localService = service
            let packet = mdnsEncodeLocalServiceAnnouncement(service, ttl: 120)
            let now = ProcessInfo.processInfo.systemUptime
            try? send(packet, via: gateway, now: now)
        }
    }

    func unpublishLocalService() {
        queue.async { [self] in
            guard let service = localService else { return }
            localService = nil
            guard !stopping else { return }
            let packet = mdnsEncodeLocalServiceAnnouncement(service, ttl: 0)
            let now = ProcessInfo.processInfo.systemUptime
            try? send(packet, via: gateway, now: now)
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.closed {
                    continuation.resume()
                    return
                }
                self.stopWaiters.append(continuation)
                self.cancel()
            }
        }
    }

    private func cancel() {
        guard !stopping else { return }
        stopping = true
        source.cancel()
        sourceIPv6?.cancel()
        fdIPv6 = nil
    }

    private func sourceClosed() {
        openSources -= 1
        guard openSources == 0 else { return }
        closed = true
        let waiters = stopWaiters
        stopWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func disableIPv6(_ error: Error) {
        guard fdIPv6 != nil else { return }
        fdIPv6 = nil
        sourceIPv6?.cancel()
        sourceIPv6 = nil
        onFailure("IPv6 mDNS stopped: \(error.localizedDescription)")
    }

    private static func interfaces(gateway: in_addr) throws
        -> (gateway: MDNSInterface, lan: [MDNSInterface], lanIPv6: [UInt32])
    {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { throw MDNSRelayError.system("Could not enumerate interfaces", errno) }
        defer { freeifaddrs(first) }
        var gatewayInterface: MDNSInterface?
        var lan: [MDNSInterface] = []
        var lanIPv6: [UInt32] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let value = entry.pointee
            let flags = Int32(value.ifa_flags)
            guard let address = value.ifa_addr,
                flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_MULTICAST != 0,
                flags & IFF_POINTOPOINT == 0
            else { continue }
            let name = String(cString: value.ifa_name)
            let index = if_nametoindex(value.ifa_name)
            guard index != 0 else { continue }
            if address.pointee.sa_family == UInt8(AF_INET6) {
                let ipv6 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                if mdnsIPv6LANEligible(name: name, flags: flags, address: ipv6), !lanIPv6.contains(index) {
                    lanIPv6.append(index)
                }
                continue
            }
            guard address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ipv4 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            let interface = MDNSInterface(index: index, address: ipv4)
            if ipv4.s_addr == gateway.s_addr { gatewayInterface = interface }
            if name.hasPrefix("en"), !lan.contains(where: { $0.index == index }) {
                lan.append(interface)
            }
        }
        guard let gatewayInterface else { throw MDNSRelayError.missingGateway }
        return (gatewayInterface, lan, lanIPv6)
    }

    private static func configure(_ fd: Int32, group: in_addr, interfaces: [MDNSInterface]) throws {
        func set<T: BitwiseCopyable>(_ level: Int32, _ option: Int32, _ value: inout T, _ label: String) throws {
            guard setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<T>.size)) == 0 else {
                throw MDNSRelayError.system(label, errno)
            }
        }
        var yes: Int32 = 1
        try set(SOL_SOCKET, SO_REUSEADDR, &yes, "Could not share mDNS port")
        try set(SOL_SOCKET, SO_REUSEPORT, &yes, "Could not share mDNS port")
        try set(IPPROTO_IP, IP_PKTINFO, &yes, "Could not enable mDNS interface metadata")
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_ANY))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw MDNSRelayError.system("Could not bind mDNS port", errno) }
        for interface in interfaces {
            var membership = ip_mreq(imr_multiaddr: group, imr_interface: interface.address)
            try set(IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership, "Could not join mDNS multicast")
        }
        var ttl: UInt8 = 255
        var loop: UInt8 = 0
        try set(IPPROTO_IP, IP_MULTICAST_TTL, &ttl, "Could not set mDNS hop limit")
        try set(IPPROTO_IP, IP_MULTICAST_LOOP, &loop, "Could not prevent mDNS feedback")
    }

    private static func configureIPv6(group: in6_addr, interfaces: [UInt32]) throws -> Int32 {
        let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw MDNSRelayError.system("Could not create IPv6 mDNS socket", errno) }
        do {
            func set<T: BitwiseCopyable>(_ level: Int32, _ option: Int32, _ value: inout T, _ label: String) throws {
                guard setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<T>.size)) == 0 else {
                    throw MDNSRelayError.system(label, errno)
                }
            }
            var yes: Int32 = 1
            try set(SOL_SOCKET, SO_REUSEADDR, &yes, "Could not share IPv6 mDNS port")
            try set(SOL_SOCKET, SO_REUSEPORT, &yes, "Could not share IPv6 mDNS port")
            try set(IPPROTO_IPV6, IPV6_V6ONLY, &yes, "Could not restrict IPv6 mDNS socket")
            try set(IPPROTO_IPV6, IPV6_2292PKTINFO, &yes, "Could not enable IPv6 mDNS interface metadata")
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.bigEndian
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bound == 0 else { throw MDNSRelayError.system("Could not bind IPv6 mDNS port", errno) }
            for index in interfaces {
                var membership = ipv6_mreq(ipv6mr_multiaddr: group, ipv6mr_interface: index)
                guard
                    setsockopt(
                        fd, IPPROTO_IPV6, IPV6_JOIN_GROUP, &membership,
                        socklen_t(MemoryLayout<ipv6_mreq>.size)) == 0
                else {
                    throw MDNSRelayError.system("Could not join IPv6 mDNS multicast", errno)
                }
            }
            var hops: Int32 = 255
            var loop: UInt32 = 0
            try set(IPPROTO_IPV6, IPV6_MULTICAST_HOPS, &hops, "Could not set IPv6 mDNS hop limit")
            try set(IPPROTO_IPV6, IPV6_MULTICAST_LOOP, &loop, "Could not prevent IPv6 mDNS feedback")
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private func receive() {
        guard !stopping else { return }
        do {
            for _ in 0..<64 {
                guard let packet = try readPacket() else { return }
                try forward(packet)
            }
        } catch {
            onFailure("mDNS relay stopped: \(error.localizedDescription)")
            cancel()
        }
    }

    private func receiveIPv6() {
        guard !stopping, let fdIPv6 else { return }
        do {
            for _ in 0..<64 {
                guard let packet = try readIPv6Packet(fdIPv6) else { return }
                guard packet.data.count >= 12,
                    mdnsIPv6LANResponse(
                        index: packet.index, lan: lanIPv6Indices,
                        senderPort: UInt16(bigEndian: packet.sender.sin6_port),
                        multicastDestination: packet.multicastDestination,
                        response: packet.data[2] & 0x80 != 0)
                else { continue }
                let now = ProcessInfo.processInfo.systemUptime
                guard !loopGuard.isEcho(packet.data, index: packet.index, now: now) else { continue }
                try send(packet.data, via: gateway, now: now)
            }
        } catch {
            disableIPv6(error)
        }
    }

    private struct IPv6Packet {
        let data: Data
        let index: UInt32
        let multicastDestination: Bool
        let sender: sockaddr_in6
    }

    private func readIPv6Packet(_ fd: Int32) throws -> IPv6Packet? {
        var bytes = [UInt8](repeating: 0, count: 65_535)
        var control = [UInt8](repeating: 0, count: 256)
        var sender = sockaddr_in6()
        var message = msghdr()
        let count = bytes.withUnsafeMutableBytes { packetBytes in
            control.withUnsafeMutableBytes { controlBytes in
                withUnsafeMutablePointer(to: &sender) { senderPointer in
                    var vector = iovec(iov_base: packetBytes.baseAddress, iov_len: packetBytes.count)
                    return withUnsafeMutablePointer(to: &vector) { vectorPointer in
                        message.msg_name = UnsafeMutableRawPointer(senderPointer)
                        message.msg_namelen = socklen_t(MemoryLayout<sockaddr_in6>.size)
                        message.msg_iov = vectorPointer
                        message.msg_iovlen = 1
                        message.msg_control = controlBytes.baseAddress
                        message.msg_controllen = socklen_t(controlBytes.count)
                        return recvmsg(fd, &message, MSG_DONTWAIT)
                    }
                }
            }
        }
        if count < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { return nil }
            throw MDNSRelayError.system("Could not receive IPv6 mDNS packet", errno)
        }
        guard message.msg_flags & (MSG_TRUNC | MSG_CTRUNC) == 0 else { return nil }
        var offset = 0
        let headerSize = (MemoryLayout<cmsghdr>.size + 3) & ~3
        while offset + headerSize <= Int(message.msg_controllen) {
            let header: cmsghdr = control.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self) }
            let length = Int(header.cmsg_len)
            guard length >= headerSize, offset + length <= Int(message.msg_controllen) else { break }
            if header.cmsg_level == IPPROTO_IPV6, header.cmsg_type == IPV6_2292PKTINFO,
                length >= headerSize + MemoryLayout<in6_pktinfo>.size
            {
                let info: in6_pktinfo = control.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: offset + headerSize, as: in6_pktinfo.self)
                }
                let destination = withUnsafeBytes(of: info.ipi6_addr) { Data($0) }
                let group = withUnsafeBytes(of: groupIPv6) { Data($0) }
                return IPv6Packet(
                    data: Data(bytes.prefix(count)), index: info.ipi6_ifindex,
                    multicastDestination: destination == group, sender: sender)
            }
            offset += (length + 3) & ~3
        }
        throw MDNSRelayError.missingPacketInfo
    }

    private struct Packet {
        let data: Data
        let index: UInt32
        let destination: in_addr
        let sender: sockaddr_in
    }

    private func readPacket() throws -> Packet? {
        var bytes = [UInt8](repeating: 0, count: 65_535)
        var control = [UInt8](repeating: 0, count: 256)
        var sender = sockaddr_in()
        var message = msghdr()
        let count = bytes.withUnsafeMutableBytes { packetBytes in
            control.withUnsafeMutableBytes { controlBytes in
                withUnsafeMutablePointer(to: &sender) { senderPointer in
                    var vector = iovec(iov_base: packetBytes.baseAddress, iov_len: packetBytes.count)
                    return withUnsafeMutablePointer(to: &vector) { vectorPointer in
                        message.msg_name = UnsafeMutableRawPointer(senderPointer)
                        message.msg_namelen = socklen_t(MemoryLayout<sockaddr_in>.size)
                        message.msg_iov = vectorPointer
                        message.msg_iovlen = 1
                        message.msg_control = controlBytes.baseAddress
                        message.msg_controllen = socklen_t(controlBytes.count)
                        return recvmsg(fd, &message, MSG_DONTWAIT)
                    }
                }
            }
        }
        if count < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK { return nil }
            throw MDNSRelayError.system("Could not receive mDNS packet", errno)
        }
        guard message.msg_flags & (MSG_TRUNC | MSG_CTRUNC) == 0 else { return nil }
        var offset = 0
        let headerSize = (MemoryLayout<cmsghdr>.size + 3) & ~3
        while offset + headerSize <= Int(message.msg_controllen) {
            let header: cmsghdr = control.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self) }
            let length = Int(header.cmsg_len)
            guard length >= headerSize, offset + length <= Int(message.msg_controllen) else { break }
            if header.cmsg_level == IPPROTO_IP, header.cmsg_type == IP_PKTINFO,
                length >= headerSize + MemoryLayout<in_pktinfo>.size
            {
                let info: in_pktinfo = control.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: offset + headerSize, as: in_pktinfo.self)
                }
                return Packet(
                    data: Data(bytes.prefix(count)), index: info.ipi_ifindex,
                    destination: info.ipi_addr, sender: sender)
            }
            offset += (length + 3) & ~3
        }
        throw MDNSRelayError.missingPacketInfo
    }

    private func forward(_ packet: Packet) throws {
        guard packet.data.count >= 12 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if loopGuard.isEcho(packet.data, index: packet.index, now: now) { return }
        switch mdnsDirection(
            index: packet.index, gateway: gateway.index, lan: lanIndices,
            senderIsGuest: packet.sender.sin_addr.s_addr == guest.s_addr,
            senderPort: UInt16(bigEndian: packet.sender.sin_port),
            multicastDestination: packet.destination.s_addr == group.s_addr,
            response: packet.data[2] & 0x80 != 0)
        {
        case .guestQuery:
            if let service = localService, mdnsQueryMatchesLocalService(packet.data, service: service) {
                let response = mdnsEncodeLocalServiceAnnouncement(service, ttl: 120)
                try send(response, via: gateway, now: now)
            }
            guard let query = multicastMDNSQuestions(packet.data) else { return }
            for interface in lan { try send(query, via: interface, now: now) }
            if let fdIPv6 {
                do {
                    for index in lanIPv6 { try sendIPv6(query, fd: fdIPv6, index: index, now: now) }
                } catch {
                    disableIPv6(error)
                }
            }
        case .lanResponse:
            try send(packet.data, via: gateway, now: now)
        case .ignore:
            break
        }
    }

    private func send(_ packet: Data, via interface: MDNSInterface, now: TimeInterval) throws {
        var address = interface.address
        guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &address, socklen_t(MemoryLayout<in_addr>.size)) == 0 else {
            throw MDNSRelayError.system("Could not select mDNS interface", errno)
        }
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = Self.port.bigEndian
        destination.sin_addr = group
        let written = packet.withUnsafeBytes { data in
            withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, data.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard written == packet.count else { throw MDNSRelayError.system("Could not forward mDNS packet", errno) }
        loopGuard.record(packet, index: interface.index, now: now)
    }

    private func sendIPv6(_ packet: Data, fd: Int32, index: UInt32, now: TimeInterval) throws {
        var outgoing = index
        guard
            setsockopt(
                fd, IPPROTO_IPV6, IPV6_MULTICAST_IF, &outgoing,
                socklen_t(MemoryLayout<UInt32>.size)) == 0
        else {
            throw MDNSRelayError.system("Could not select IPv6 mDNS interface", errno)
        }
        var destination = sockaddr_in6()
        destination.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        destination.sin6_family = sa_family_t(AF_INET6)
        destination.sin6_port = Self.port.bigEndian
        destination.sin6_addr = groupIPv6
        destination.sin6_scope_id = index
        let written = packet.withUnsafeBytes { data in
            withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, data.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        guard written == packet.count else { throw MDNSRelayError.system("Could not forward IPv6 mDNS packet", errno) }
        loopGuard.record(packet, index: index, now: now)
    }
}
