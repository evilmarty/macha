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
        case .missingLAN: "No active IPv4 local network interface supports multicast."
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

func mdnsDirection(index: UInt32, gateway: UInt32, lan: Set<UInt32>, senderIsGuest: Bool,
                   senderPort: UInt16, multicastDestination: Bool, response: Bool) -> MDNSDirection {
    guard senderPort == 5353, multicastDestination else { return .ignore }
    if index == gateway, senderIsGuest, !response { return .guestQuery }
    if lan.contains(index), response { return .lanResponse }
    return .ignore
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
    private var stopping = false
    private var closed = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var loopGuard = MDNSLoopGuard()

    init(gateway: String, guest: String, onFailure: @escaping @Sendable (String) -> Void) throws {
        var guestAddress = in_addr()
        var gatewayAddress = in_addr()
        var groupAddress = in_addr()
        guard inet_pton(AF_INET, guest, &guestAddress) == 1,
              inet_pton(AF_INET, gateway, &gatewayAddress) == 1,
              inet_pton(AF_INET, "224.0.0.251", &groupAddress) == 1 else {
            throw MDNSRelayError.system("Invalid mDNS address", EINVAL)
        }
        let interfaces = try Self.interfaces(gateway: gatewayAddress)
        self.guest = guestAddress
        self.gateway = interfaces.gateway
        self.lan = interfaces.lan
        self.lanIndices = Set(interfaces.lan.map(\.index))
        self.group = groupAddress
        self.onFailure = onFailure
        let socketFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socketFD >= 0 else { throw MDNSRelayError.system("Could not create mDNS socket", errno) }
        do {
            try Self.configure(socketFD, group: groupAddress, interfaces: [interfaces.gateway] + interfaces.lan)
        } catch {
            Darwin.close(socketFD)
            throw error
        }
        fd = socketFD
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.receive() }
        source.setCancelHandler { [weak self, socketFD] in
            Darwin.close(socketFD)
            guard let self else { return }
            self.closed = true
            let waiters = self.stopWaiters
            self.stopWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        source.resume()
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
    }

    private static func interfaces(gateway: in_addr) throws -> (gateway: MDNSInterface, lan: [MDNSInterface]) {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { throw MDNSRelayError.system("Could not enumerate interfaces", errno) }
        defer { freeifaddrs(first) }
        var gatewayInterface: MDNSInterface?
        var lan: [MDNSInterface] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let value = entry.pointee
            let flags = Int32(value.ifa_flags)
            guard let address = value.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_MULTICAST != 0,
                  flags & IFF_POINTOPOINT == 0 else { continue }
            let name = String(cString: value.ifa_name)
            let index = if_nametoindex(value.ifa_name)
            guard index != 0 else { continue }
            let ipv4 = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            let interface = MDNSInterface(index: index, address: ipv4)
            if ipv4.s_addr == gateway.s_addr { gatewayInterface = interface }
            if name.hasPrefix("en"), !lan.contains(where: { $0.index == index }) {
                lan.append(interface)
            }
        }
        guard let gatewayInterface else { throw MDNSRelayError.missingGateway }
        guard !lan.isEmpty else { throw MDNSRelayError.missingLAN }
        return (gatewayInterface, lan)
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

    private func receive() {
        guard !stopping else { return }
        do {
            for _ in 0..<64 {
                guard let packet = try readPacket() else { return }
                try forward(packet)
            }
        } catch {
            onFailure(error.localizedDescription)
            cancel()
        }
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
               length >= headerSize + MemoryLayout<in_pktinfo>.size {
                let info: in_pktinfo = control.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: offset + headerSize, as: in_pktinfo.self)
                }
                return Packet(data: Data(bytes.prefix(count)), index: info.ipi_ifindex,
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
        switch mdnsDirection(index: packet.index, gateway: gateway.index, lan: lanIndices,
                             senderIsGuest: packet.sender.sin_addr.s_addr == guest.s_addr,
                             senderPort: UInt16(bigEndian: packet.sender.sin_port),
                             multicastDestination: packet.destination.s_addr == group.s_addr,
                             response: packet.data[2] & 0x80 != 0) {
        case .guestQuery:
            guard let query = multicastMDNSQuestions(packet.data) else { return }
            for interface in lan { try send(query, via: interface, now: now) }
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
}
