import Foundation
import Network

enum CoreHTTPPortError: LocalizedError {
    case invalidConfiguration
    case unsupportedVersion(Int)
    case ambiguous
    case localNetworkDenied

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "Could not read Home Assistant's HTTP port configuration."
        case .unsupportedVersion(let version):
            "Home Assistant's HTTP configuration version \(version) is not supported."
        case .ambiguous:
            "Home Assistant responded on multiple configured ports; the active port cannot be determined."
        case .localNetworkDenied:
            "macOS denied local network access. Allow macHA in System Settings > Privacy & Security > Local Network, then restart Core."
        }
    }
}

private final class AccessGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private let connection: NWConnection

    init(_ continuation: CheckedContinuation<Void, Error>, connection: NWConnection) {
        self.continuation = continuation
        self.connection = connection
    }

    func update(_ state: NWConnection.State) {
        switch state {
        case .ready, .failed:
            finish(
                connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                    ? .failure(CoreHTTPPortError.localNetworkDenied) : .success(()))
        case .waiting:
            if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                finish(.failure(CoreHTTPPortError.localNetworkDenied))
            }
        default:
            break
        }
    }

    func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        if let pending {
            connection.stateUpdateHandler = nil
            connection.cancel()
            pending.resume(with: result)
        }
    }
}

enum CoreHTTPPorts {
    private struct Store: Decodable {
        struct Settings: Decodable {
            let serverPort: Int?
            let error: String?

            enum CodingKeys: String, CodingKey {
                case serverPort = "server_port"
                case error
            }
        }
        struct Contents: Decodable {
            let serverPort: Int?
            let stable: Settings?
            let pending: Settings?

            enum CodingKeys: String, CodingKey {
                case serverPort = "server_port"
                case stable
                case pending
            }
        }
        let version: Int
        let data: Contents
    }

    static func candidates(from data: Data) throws -> [UInt16] {
        let store: Store
        do {
            store = try JSONDecoder().decode(Store.self, from: data)
        } catch {
            throw CoreHTTPPortError.invalidConfiguration
        }
        let configured: [Int?]
        switch store.version {
        case 1:
            configured = [store.data.serverPort]
        case 2, 3:
            guard let stable = store.data.stable else { throw CoreHTTPPortError.invalidConfiguration }
            configured =
                [stable.serverPort]
                + (store.data.pending.flatMap { $0.error == nil ? [$0.serverPort] : nil } ?? [])
        default:
            throw CoreHTTPPortError.unsupportedVersion(store.version)
        }
        var result: [UInt16] = []
        for value in configured {
            guard let value, let port = UInt16(exactly: value), port != 0 else {
                throw CoreHTTPPortError.invalidConfiguration
            }
            if !result.contains(port) { result.append(port) }
        }
        if !result.contains(8123) { result.append(8123) }
        return result
    }

    static func activePort(
        in candidates: [UInt16],
        isReady: @Sendable (UInt16) async throws -> Bool
    ) async throws -> UInt16? {
        var active: UInt16?
        for port in candidates where try await isReady(port) {
            guard let previous = active else {
                active = port
                continue
            }
            let previousReady = try await isReady(previous)
            let currentReady = try await isReady(port)
            if previousReady && currentReady { throw CoreHTTPPortError.ambiguous }
            active = currentReady ? port : (previousReady ? previous : nil)
        }
        return active
    }

    static func checkLocalAccess(to guest: String, port: UInt16) async throws {
        let connection = NWConnection(
            host: NWEndpoint.Host(guest),
            port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = AccessGate(continuation, connection: connection)
            connection.stateUpdateHandler = { state in gate.update(state) }
            connection.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { gate.finish(.success(())) }
        }
    }
}
