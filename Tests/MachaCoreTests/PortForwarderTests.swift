import Darwin
import Network
import XCTest

@testable import MachaCore

final class PortForwarderTests: XCTestCase {
    func testCanRebindAfterStopping() async throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(socketFD, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        XCTAssertEqual(
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
            }, 0)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)))
        close(socketFD)

        for _ in 0..<10 {
            let forwarder = PortForwarder(addresses: ["127.0.0.1"], port: port)
            try await forwarder.start(guest: "127.0.0.1") { _ in }
            try await forwarder.stop()
        }
    }

    func testForwardsTrafficInBothDirections() async throws {
        let target = try NWListener(using: .tcp, on: .any)
        let targetReady = expectation(description: "target listener ready")
        target.stateUpdateHandler = { state in
            if case .ready = state { targetReady.fulfill() }
        }
        target.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, _ in
                connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        target.start(queue: .global())
        defer { target.cancel() }
        await fulfillment(of: [targetReady], timeout: 3)
        let targetPort = try XCTUnwrap(target.port)

        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(socketFD, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        XCTAssertEqual(
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
            }, 0)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)))
        close(socketFD)

        let forwarder = PortForwarder(addresses: ["127.0.0.1"], port: port)
        try await forwarder.start(guest: "127.0.0.1", guestPort: targetPort) { _ in }
        let received = expectation(description: "echo returned through the forwarder")
        let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { client.cancel() }
        client.stateUpdateHandler = { state in
            if case .ready = state {
                client.send(content: Data("macha-probe".utf8), completion: .contentProcessed { _ in })
                client.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, _ in
                    XCTAssertEqual(data, Data("macha-probe".utf8))
                    received.fulfill()
                }
            }
        }
        client.start(queue: .global())
        await fulfillment(of: [received], timeout: 3)
        try await forwarder.stop()
    }

    func testForwardsUDPTrafficInBothDirections() async throws {
        let target = try NWListener(using: .udp, on: .any)
        let targetReady = expectation(description: "udp target listener ready")
        target.stateUpdateHandler = { state in
            if case .ready = state { targetReady.fulfill() }
        }
        target.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receiveMessage { data, _, _, _ in
                connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        target.start(queue: .global())
        defer { target.cancel() }
        await fulfillment(of: [targetReady], timeout: 3)
        let targetPort = try XCTUnwrap(target.port)

        let socketFD = socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(socketFD, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        XCTAssertEqual(
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
            }, 0)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)))
        close(socketFD)

        let forwarder = PortForwarder(addresses: ["127.0.0.1"], port: port, transport: .udp)
        try await forwarder.start(guest: "127.0.0.1", guestPort: targetPort) { _ in }
        let received = expectation(description: "udp echo returned through the forwarder")
        let client = NWConnection(host: "127.0.0.1", port: port, using: .udp)
        defer { client.cancel() }
        client.stateUpdateHandler = { state in
            if case .ready = state {
                client.send(content: Data("macha-udp".utf8), completion: .contentProcessed { _ in })
                client.receiveMessage { data, _, _, _ in
                    XCTAssertEqual(data, Data("macha-udp".utf8))
                    received.fulfill()
                }
            }
        }
        client.start(queue: .global())
        await fulfillment(of: [received], timeout: 3)
        try await forwarder.stop()
    }

    func testDistinctInterfacesSharePortButDuplicateAddressFails() async throws {
        let addresses = try localAddresses()
        guard addresses.count > 1 else { throw XCTSkip("No active LAN IPv4 address") }
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(socketFD, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        XCTAssertEqual(
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(socketFD, $0, &length)
                }
            }, 0)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)))
        close(socketFD)

        let forwarder = PortForwarder(addresses: addresses, port: port)
        try await forwarder.start(guest: "127.0.0.1") { _ in }
        let duplicate = PortForwarder(addresses: ["127.0.0.1"], port: port)
        do {
            try await duplicate.start(guest: "127.0.0.1") { _ in }
            XCTFail("An existing listener must not be displaced")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("port \(port.rawValue)"))
        }
        try await duplicate.stop()
        try await forwarder.stop()
    }

    func testOccupiedPortFailsWithoutDisplacingListener() async throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(socketFD, 0)
        defer { close(socketFD) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(socketFD, 1), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(socketFD, $0, &length)
                }
            }, 0)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)))
        let forwarder = PortForwarder(addresses: ["127.0.0.1"], port: port)
        do {
            try await forwarder.start(guest: "127.0.0.1") { _ in }
            XCTFail("An occupied port must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("listen"))
        }
        try await forwarder.stop()
    }

    func testStopClosesActiveTCPRelays() async throws {
        let target = try NWListener(using: .tcp, on: .any)
        let targetReady = expectation(description: "target listener ready")
        let targetAccepted = expectation(description: "target accepted relayed connection")
        target.stateUpdateHandler = { state in
            if case .ready = state { targetReady.fulfill() }
        }
        final class ConnectionBox: @unchecked Sendable {
            var connection: NWConnection?
        }
        let heldServerConnection = ConnectionBox()
        target.newConnectionHandler = { connection in
            heldServerConnection.connection = connection
            connection.start(queue: .global())
            targetAccepted.fulfill()
        }
        target.start(queue: .global())
        defer {
            heldServerConnection.connection?.cancel()
            target.cancel()
        }
        await fulfillment(of: [targetReady], timeout: 3)
        let targetPort = try XCTUnwrap(target.port)

        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(socketFD, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        XCTAssertEqual(
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
            }, 0)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)))
        close(socketFD)

        let forwarder = PortForwarder(addresses: ["127.0.0.1"], port: port)
        try await forwarder.start(guest: "127.0.0.1", guestPort: targetPort) { _ in }

        let clientReady = expectation(description: "client connected")
        let clientClosed = expectation(description: "client observed EOF or error after stop")
        let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { client.cancel() }
        client.stateUpdateHandler = { state in
            if case .ready = state { clientReady.fulfill() }
        }
        client.start(queue: .global())
        await fulfillment(of: [clientReady, targetAccepted], timeout: 3)

        client.receive(minimumIncompleteLength: 1, maximumLength: 64) { _, _, isComplete, error in
            if isComplete || error != nil {
                clientClosed.fulfill()
            }
        }

        try await forwarder.stop()
        await fulfillment(of: [clientClosed], timeout: 3)
    }
}
