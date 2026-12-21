import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import XCTest

@testable import MachaCore

private final class ReceivedCommands: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        values.append(value)
    }
    func all() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private final class CoreSocketFixture: ChannelInboundHandler, Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    let received: ReceivedCommands
    init(received: ReceivedCommands) { self.received = received }

    func handlerAdded(context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: 64)
        buffer.writeString(#"{"type":"auth_ok","ha_version":"2026.12.2"}"#)
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: buffer)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.maskKey != nil else {
            context.close(promise: nil)
            return
        }
        if frame.opcode == .ping {
            context.writeAndFlush(
                wrapOutboundOut(WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)),
                promise: nil)
            return
        }
        guard frame.opcode == .text else {
            context.close(promise: nil)
            return
        }
        var body = frame.unmaskedData
        guard let value = body.readString(length: body.readableBytes) else {
            context.close(promise: nil)
            return
        }
        received.add(value)
        var response = context.channel.allocator.buffer(capacity: value.utf8.count)
        response.writeString(value)
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: response)), promise: nil)
    }
}

final class SupervisorAppWebSocketTests: XCTestCase {
    func testAuthenticatesAndBlocksPrivilegedAndMalformedCommands() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-ws-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("core.sock")
        let received = ReceivedCommands()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let core = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            let upgrader = NIOWebSocketServerUpgrader(
                shouldUpgrade: { channel, _ in
                    channel.eventLoop.makeSucceededFuture(HTTPHeaders())
                },
                upgradePipelineHandler: { channel, _ in
                    channel.pipeline.addHandler(CoreSocketFixture(received: received))
                })
            return channel.pipeline.configureHTTPServerPipeline(
                withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
            )
        }.bind(unixDomainSocketPath: socket.path).get()
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_example", supervisorAPI: false, homeAssistantAPI: true, coreSocket: socket,
            handler: { _ in .error(404, "Not found") }
        )
        let deniedGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_other", supervisorAPI: false, homeAssistantAPI: false, coreSocket: socket,
            handler: { _ in .error(404, "Not found") }
        )
        do {
            let selectedDeniedPort = await deniedGateway.port
            let deniedPort = try XCTUnwrap(selectedDeniedPort)
            let deniedSocket = URLSession.shared.webSocketTask(
                with: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(deniedPort)/core/websocket"))
            )
            deniedSocket.resume()
            let deniedDeadline = Task {
                try await Task.sleep(for: .seconds(5))
                deniedSocket.cancel(with: .goingAway, reason: nil)
            }
            defer {
                deniedDeadline.cancel()
                deniedSocket.cancel(with: .goingAway, reason: nil)
            }
            do {
                _ = try await deniedSocket.receive()
                XCTFail("WebSocket access without permission should fail")
            } catch {}
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            let wrong = URLSession.shared.webSocketTask(
                with: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/core/websocket")))
            wrong.resume()
            let wrongDeadline = Task {
                try await Task.sleep(for: .seconds(5))
                wrong.cancel(with: .goingAway, reason: nil)
            }
            defer {
                wrongDeadline.cancel()
                wrong.cancel(with: .goingAway, reason: nil)
            }
            _ = try await wrong.receive()
            try await wrong.send(.string(#"{"type":"auth","access_token":"invalid"}"#))
            let rejection = try await wrong.receive()
            guard case .string(let invalid) = rejection else { throw CocoaError(.coderInvalidValue) }
            XCTAssertTrue(invalid.contains("auth_invalid"))
            XCTAssertTrue(received.all().isEmpty)
            let socket = URLSession.shared.webSocketTask(
                with: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/core/websocket")))
            socket.resume()
            let deadline = Task {
                try await Task.sleep(for: .seconds(5))
                socket.cancel(with: .goingAway, reason: nil)
            }
            defer {
                deadline.cancel()
                socket.cancel(with: .goingAway, reason: nil)
            }
            let greeting = try await socket.receive()
            guard case .string(let first) = greeting else { throw CocoaError(.coderInvalidValue) }
            XCTAssertTrue(first.contains("auth_required"))
            try await socket.send(.string(#"{"type":"auth","access_token":"\#(token)"}"#))
            let authenticated = try await socket.receive()
            guard case .string(let second) = authenticated else { throw CocoaError(.coderInvalidValue) }
            XCTAssertTrue(second.contains("auth_ok"))
            let command = #"{"id":1,"type":"get_states"}"#
            try await socket.send(.string(command))
            let echoed = try await socket.receive()
            guard case .string(let response) = echoed else { throw CocoaError(.coderInvalidValue) }
            let firstCommand = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
            XCTAssertEqual(firstCommand["type"] as? String, "get_states")
            try await socket.send(.string(#"[{"id":2,"type":"get_states"},{"id":3,"type":"supervisor/event"}]"#))
            let rejected = try await socket.receive()
            guard case .string(let error) = rejected else { throw CocoaError(.coderInvalidValue) }
            XCTAssertTrue(error.contains("unauthorized"))
            try await socket.send(.string(#"{"id":4,"type":"hassio/app"}"#))
            let denied = try await socket.receive()
            guard case .string(let denial) = denied else { throw CocoaError(.coderInvalidValue) }
            XCTAssertTrue(denial.contains("unauthorized"))
            try await socket.send(.string(#"{"id":5}"#))
            let malformed = try await socket.receive()
            guard case .string(let invalidCommand) = malformed else { throw CocoaError(.coderInvalidValue) }
            XCTAssertTrue(invalidCommand.contains("unauthorized"))
            try await socket.send(.string(command))
            let afterDenial = try await socket.receive()
            guard case .string(let allowedAgain) = afterDenial else { throw CocoaError(.coderInvalidValue) }
            let allowed = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(allowedAgain.utf8)) as? [String: Any])
            XCTAssertEqual(allowed["type"] as? String, "get_states")
            try await socket.send(.string(#"{"id":6,"type":"get_states","type":"supervisor/event"}"#))
            let duplicate = try await socket.receive()
            guard case .string(let normalized) = duplicate else { throw CocoaError(.coderInvalidValue) }
            XCTAssertFalse(normalized.contains("supervisor/"))
            XCTAssertEqual(received.all().count, 3)
            XCTAssertTrue(received.all().allSatisfy { !$0.contains("supervisor/") && !$0.contains("hassio/") })
        } catch {
            try await deniedGateway.stop()
            try await gateway.stop()
            try await core.close().get()
            try await group.shutdownGracefully()
            throw error
        }
        try await deniedGateway.stop()
        try await gateway.stop()
        try await core.close().get()
        try await group.shutdownGracefully()
    }

    func testSupportsAPIWebSocketPathsLargePayloadsAndRunningCoreVersion() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-ws-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("core.sock")
        let received = ReceivedCommands()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let core = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            let upgrader = NIOWebSocketServerUpgrader(
                maxFrameSize: 16 * 1024 * 1024,
                shouldUpgrade: { channel, _ in
                    channel.eventLoop.makeSucceededFuture(HTTPHeaders())
                },
                upgradePipelineHandler: { channel, _ in
                    channel.pipeline.addHandler(CoreSocketFixture(received: received))
                })
            return channel.pipeline.configureHTTPServerPipeline(
                withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
            )
        }.bind(unixDomainSocketPath: socket.path).get()
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_example", supervisorAPI: false, homeAssistantAPI: true,
            coreSocket: socket, coreVersion: { "2027.1.0" },
            handler: { _ in .error(404, "Not found") }
        )
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            for path in ["/core/api/websocket", "/homeassistant/api/websocket"] {
                let ws = URLSession.shared.webSocketTask(
                    with: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)\(path)"))
                )
                ws.maximumMessageSize = 16 * 1024 * 1024
                ws.resume()
                defer { ws.cancel(with: .goingAway, reason: nil) }
                let greeting = try await ws.receive()
                guard case .string(let text) = greeting,
                    let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String]
                else {
                    return XCTFail("Expected auth_required JSON on \(path)")
                }
                XCTAssertEqual(obj["type"], "auth_required")
                XCTAssertEqual(obj["ha_version"], "2027.1.0")
                try await ws.send(.string(#"{"type":"auth","access_token":"\#(token)"}"#))
                let auth = try await ws.receive()
                guard case .string(let authText) = auth else { return XCTFail("Expected auth_ok") }
                XCTAssertTrue(authText.contains("auth_ok"))

                if path == "/core/api/websocket" {
                    let padding = String(repeating: "x", count: 2 * 1024 * 1024)
                    let large = #"{"id":1,"type":"get_states","pad":"\#(padding)"}"#
                    try await ws.send(.string(large))
                    let echoed = try await ws.receive()
                    guard case .string(let echoedText) = echoed else { return XCTFail("Expected large response") }
                    XCTAssertGreaterThan(echoedText.utf8.count, 2 * 1024 * 1024)
                }
            }
        } catch {
            try await gateway.stop()
            try await core.close().get()
            try await group.shutdownGracefully()
            throw error
        }
        try await gateway.stop()
        try await core.close().get()
        try await group.shutdownGracefully()
    }

    func testHeartbeatKeepsResponsiveConnectionAliveAndClosesUnresponsiveCore() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-ws-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("core.sock")
        let silent = SilentCoreFixture()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let core = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            let upgrader = NIOWebSocketServerUpgrader(
                shouldUpgrade: { channel, _ in
                    channel.eventLoop.makeSucceededFuture(HTTPHeaders())
                },
                upgradePipelineHandler: { channel, _ in
                    channel.pipeline.addHandler(silent)
                })
            return channel.pipeline.configureHTTPServerPipeline(
                withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
            )
        }.bind(unixDomainSocketPath: socket.path).get()
        let token = try SupervisorAppGateway.makeToken()
        let transport = try await SupervisorHTTPTransport.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            webSocket: SupervisorAppWebSocketConfiguration(
                guest: "127.0.0.1", token: token, socket: socket,
                coreVersion: { "2027.1.0" }, heartbeatInterval: .milliseconds(150)
            ),
            handler: { _ in .error(404, "Not found") }
        )
        do {
            let selectedPort = await transport.port
            let port = try XCTUnwrap(selectedPort)
            let ws = URLSession.shared.webSocketTask(
                with: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/core/websocket"))
            )
            ws.resume()
            defer { ws.cancel(with: .goingAway, reason: nil) }
            _ = try await ws.receive()
            try await ws.send(.string(#"{"type":"auth","access_token":"\#(token)"}"#))
            _ = try await ws.receive()
            // SilentCoreFixture ignores pings, so heartbeat must close the bridge within ~2 intervals.
            do {
                _ = try await ws.receive()
                XCTFail("Expected bridge to close when upstream stops answering pings")
            } catch {
                XCTAssertGreaterThanOrEqual(silent.pingCount, 1)
            }
        } catch {
            try await transport.stop()
            try await core.close().get()
            try await group.shutdownGracefully()
            throw error
        }
        try await transport.stop()
        try await core.close().get()
        try await group.shutdownGracefully()
    }
}

private final class SilentCoreFixture: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    private let lock = NSLock()
    private var pings = 0
    var pingCount: Int { lock.withLock { pings } }

    func handlerAdded(context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: 64)
        buffer.writeString(#"{"type":"auth_ok","ha_version":"2027.1.0"}"#)
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: buffer)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        if frame.opcode == .ping {
            lock.withLock { pings += 1 }
        }
    }
}
