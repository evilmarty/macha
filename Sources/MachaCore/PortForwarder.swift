import Darwin
import Foundation
import Network

enum ForwardError: LocalizedError {
    case addressEnumeration(Int32)
    case addressLookup(String)
    case listener(UInt16, String)

    var errorDescription: String? {
        switch self {
        case .addressEnumeration(let code):
            "Could not enumerate network interfaces: \(String(cString: strerror(code)))"
        case .addressLookup(let message):
            "Could not determine a network address: \(message)"
        case .listener(let port, let message):
            "Could not listen on port \(port): \(message)"
        }
    }
}

func localAddresses(including extraAddress: String? = nil) throws -> [String] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { throw ForwardError.addressEnumeration(errno) }
    defer { freeifaddrs(first) }
    var addresses: Set<String> = ["127.0.0.1"]
    var current = first
    while let entry = current {
        defer { current = entry.pointee.ifa_next }
        let value = entry.pointee
        let flags = Int32(value.ifa_flags)
        guard let address = value.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
            flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
            flags & IFF_POINTOPOINT == 0
        else { continue }
        let isLAN = String(cString: value.ifa_name).hasPrefix("en")
        guard isLAN || extraAddress != nil else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let code = getnameinfo(
            address, socklen_t(MemoryLayout<sockaddr_in>.size),
            &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        guard code == 0 else { throw ForwardError.addressLookup(String(cString: gai_strerror(code))) }
        let hostAddress = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if isLAN || hostAddress == extraAddress { addresses.insert(hostAddress) }
    }
    return addresses.sorted()
}

private final class ListenerGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var stopContinuation: CheckedContinuation<Void, Error>?
    private var ready = false
    private var stopped = false
    private var closing = false
    private let port: UInt16
    private let onFailure: @Sendable (String) -> Void

    init(
        _ continuation: CheckedContinuation<Void, Error>, port: UInt16,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.continuation = continuation
        self.port = port
        self.onFailure = onFailure
    }

    func update(_ state: NWListener.State) {
        lock.lock()
        switch state {
        case .ready:
            ready = true
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        case .failed(let error):
            let pending = continuation
            continuation = nil
            let wasReady = ready && !closing
            lock.unlock()
            if let pending {
                pending.resume(throwing: ForwardError.listener(port, error.localizedDescription))
            } else if wasReady {
                onFailure(error.localizedDescription)
            }
        case .cancelled:
            stopped = true
            let pending = continuation
            continuation = nil
            let stopping = stopContinuation
            stopContinuation = nil
            lock.unlock()
            pending?.resume(throwing: ForwardError.listener(port, "Listener was cancelled."))
            stopping?.resume()
        default:
            lock.unlock()
        }
    }

    func timeout() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(throwing: ForwardError.listener(port, "Listener did not become ready."))
    }

    func cancel(_ listener: NWListener) {
        lock.lock()
        closing = true
        lock.unlock()
        listener.cancel()
    }

    func waitForStop(on queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            let alreadyStopped = stopped
            if !alreadyStopped { stopContinuation = continuation }
            lock.unlock()
            if alreadyStopped {
                continuation.resume()
            } else {
                queue.asyncAfter(deadline: .now() + 10) { [self] in
                    lock.lock()
                    let pending = stopContinuation
                    stopContinuation = nil
                    lock.unlock()
                    pending?.resume(throwing: ForwardError.listener(port, "Listener did not stop."))
                }
            }
        }
    }
}

private protocol ActiveRelay: AnyObject, Sendable {
    func cancel()
}

private final class RelayTracker: @unchecked Sendable {
    private var relays: [ObjectIdentifier: any ActiveRelay] = [:]
    private var closed = false

    func add(_ relay: any ActiveRelay) -> Bool {
        guard !closed else { return false }
        relays[ObjectIdentifier(relay)] = relay
        return true
    }

    func remove(_ id: ObjectIdentifier) {
        relays.removeValue(forKey: id)
    }

    func closeAll() {
        closed = true
        let active = Array(relays.values)
        relays.removeAll()
        for relay in active {
            relay.cancel()
        }
    }
}

private final class TCPRelay: ActiveRelay, @unchecked Sendable {
    private let incoming: NWConnection
    private let outgoing: NWConnection
    private let queue: DispatchQueue
    private let onFailure: @Sendable (String) -> Void
    private let onClose: @Sendable (ObjectIdentifier) -> Void
    private var completed = 0
    private var cancelled = false

    init(
        incoming: NWConnection, guest: String, port: NWEndpoint.Port, queue: DispatchQueue,
        onFailure: @escaping @Sendable (String) -> Void,
        onClose: @escaping @Sendable (ObjectIdentifier) -> Void
    ) {
        self.incoming = incoming
        self.outgoing = NWConnection(host: NWEndpoint.Host(guest), port: port, using: .tcp)
        self.queue = queue
        self.onFailure = onFailure
        self.onClose = onClose
    }

    func start() {
        outgoing.stateUpdateHandler = { [weak self] state in
            guard let self, case .waiting = state,
                self.outgoing.currentPath?.unsatisfiedReason == .localNetworkDenied
            else { return }
            self.onFailure(
                "macOS denied local network access. Allow macHA in System Settings > Privacy & Security > Local Network, then restart Core."
            )
            self.cancel()
        }
        incoming.start(queue: queue)
        outgoing.start(queue: queue)
        transfer(from: incoming, to: outgoing)
        transfer(from: outgoing, to: incoming)
    }

    private func transfer(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, complete, error in
            guard !cancelled else { return }
            if error != nil {
                cancel()
                return
            }
            if let data, !data.isEmpty {
                destination.send(
                    content: data,
                    completion: .contentProcessed { [self] error in
                        if error != nil {
                            cancel()
                            return
                        }
                        if complete { finish(destination) } else { transfer(from: source, to: destination) }
                    })
            } else if complete {
                finish(destination)
            } else {
                transfer(from: source, to: destination)
            }
        }
    }

    private func finish(_ destination: NWConnection) {
        destination.send(
            content: nil, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { [self] error in
                if error != nil {
                    cancel()
                    return
                }
                completed += 1
                if completed == 2 { cancel() }
            })
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        incoming.cancel()
        outgoing.cancel()
        onClose(ObjectIdentifier(self))
    }
}

private final class UDPRelay: ActiveRelay, @unchecked Sendable {
    private let incoming: NWConnection
    private let outgoing: NWConnection
    private let queue: DispatchQueue
    private let onFailure: @Sendable (String) -> Void
    private let onClose: @Sendable (ObjectIdentifier) -> Void
    private var idleTimer: DispatchWorkItem?
    private var cancelled = false

    init(
        incoming: NWConnection, guest: String, port: NWEndpoint.Port, queue: DispatchQueue,
        onFailure: @escaping @Sendable (String) -> Void,
        onClose: @escaping @Sendable (ObjectIdentifier) -> Void
    ) {
        self.incoming = incoming
        self.outgoing = NWConnection(host: NWEndpoint.Host(guest), port: port, using: .udp)
        self.queue = queue
        self.onFailure = onFailure
        self.onClose = onClose
    }

    func start() {
        outgoing.stateUpdateHandler = { [weak self] state in
            guard let self, case .waiting = state,
                self.outgoing.currentPath?.unsatisfiedReason == .localNetworkDenied
            else { return }
            self.onFailure(
                "macOS denied local network access. Allow macHA in System Settings > Privacy & Security > Local Network, then restart Core."
            )
            self.cancel()
        }
        incoming.start(queue: queue)
        outgoing.start(queue: queue)
        resetIdleTimer()
        transfer(from: incoming, to: outgoing)
        transfer(from: outgoing, to: incoming)
    }

    private func resetIdleTimer() {
        idleTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.cancel() }
        idleTimer = item
        queue.asyncAfter(deadline: .now() + 60, execute: item)
    }

    private func transfer(from source: NWConnection, to destination: NWConnection) {
        source.receiveMessage { [self] data, _, _, error in
            guard !cancelled else { return }
            if error != nil {
                cancel()
                return
            }
            resetIdleTimer()
            if let data, !data.isEmpty {
                destination.send(
                    content: data,
                    completion: .contentProcessed { [self] error in
                        if error != nil {
                            cancel()
                            return
                        }
                        transfer(from: source, to: destination)
                    })
            } else {
                transfer(from: source, to: destination)
            }
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        idleTimer?.cancel()
        idleTimer = nil
        incoming.cancel()
        outgoing.cancel()
        onClose(ObjectIdentifier(self))
    }
}

actor PortForwarder {
    private let queue = DispatchQueue(label: "app.macha.forwarder")
    private var listeners: [(NWListener, ListenerGate)] = []
    private var relayTracker: RelayTracker?
    private var stopping: Task<Void, Error>?
    let addresses: [String]
    private let port: NWEndpoint.Port
    private let transport: SupervisorAppPort.Transport

    init(addresses: [String], port: NWEndpoint.Port = 8123, transport: SupervisorAppPort.Transport = .tcp) {
        self.addresses = addresses
        self.port = port
        self.transport = transport
    }

    func start(
        guest: String, guestPort: NWEndpoint.Port? = nil,
        onFailure: @escaping @Sendable (String) -> Void
    ) async throws {
        let tracker = RelayTracker()
        relayTracker = tracker
        do {
            for address in addresses {
                let parameters: NWParameters = transport == .udp ? .udp : .tcp
                parameters.allowLocalEndpointReuse = true
                parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: port)
                let listener = try NWListener(using: parameters)
                let transport = self.transport
                listener.newConnectionHandler = { [queue, port, tracker] connection in
                    switch transport {
                    case .tcp:
                        let relay = TCPRelay(
                            incoming: connection, guest: guest, port: guestPort ?? port, queue: queue,
                            onFailure: onFailure, onClose: { tracker.remove($0) }
                        )
                        if tracker.add(relay) { relay.start() } else { connection.cancel() }
                    case .udp:
                        let relay = UDPRelay(
                            incoming: connection, guest: guest, port: guestPort ?? port, queue: queue,
                            onFailure: onFailure, onClose: { tracker.remove($0) }
                        )
                        if tracker.add(relay) { relay.start() } else { connection.cancel() }
                    }
                }
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let gate = ListenerGate(continuation, port: port.rawValue, onFailure: onFailure)
                    listeners.append((listener, gate))
                    listener.stateUpdateHandler = { state in gate.update(state) }
                    listener.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + 10) { gate.timeout() }
                }
            }
        } catch {
            let original = error
            do { try await stop() } catch {
                throw ForwardError.listener(
                    port.rawValue, "\(original.localizedDescription) Cleanup also failed: \(error.localizedDescription)"
                )
            }
            throw original
        }
    }

    func stop() async throws {
        if let stopping {
            try await stopping.value
            return
        }
        let current = listeners
        listeners = []
        let tracker = relayTracker
        relayTracker = nil
        for (listener, gate) in current { gate.cancel(listener) }
        if let tracker {
            queue.async { tracker.closeAll() }
        }
        let task = Task {
            for (_, gate) in current { try await gate.waitForStop(on: queue) }
        }
        stopping = task
        defer { stopping = nil }
        try await task.value
    }
}
