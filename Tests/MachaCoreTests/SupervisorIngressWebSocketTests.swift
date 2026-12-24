import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import XCTest

@testable import MachaCore

actor IngressSocketGuest: SupervisorAppGuest {
    private var waiters: [CheckedContinuation<Int32, any Error>] = []
    private var stopped = false

    func create() async throws {}
    func start() async throws {}

    func wait() async throws -> Int32 {
        if stopped { return 0 }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    func stop(graceful: Bool) async throws {
        stopped = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(returning: 0)
        }
    }

    func address() async throws -> String { "127.0.0.1" }
}

private final class IngressSocketCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HTTPRequestHead?
    func set(_ head: HTTPRequestHead) {
        lock.lock()
        defer { lock.unlock() }
        value = head
    }
    func get() -> HTTPRequestHead? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

final class IngressSocketEcho: ChannelInboundHandler, Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    func handlerAdded(context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: 5)
        buffer.writeString("ready")
        context.writeAndFlush(
            wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: buffer)),
            promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.maskKey != nil else {
            context.close(promise: nil)
            return
        }
        let echo = WebSocketFrame(fin: frame.fin, opcode: frame.opcode, data: frame.unmaskedData)
        context.writeAndFlush(wrapOutboundOut(echo), promise: nil)
    }
}

private final class IngressSocketClient: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart
    let target: String
    let cookie: String
    let result: EventLoopPromise<HTTPResponseHead>
    private var complete = false

    init(target: String, cookie: String, result: EventLoopPromise<HTTPResponseHead>) {
        self.target = target
        self.cookie = cookie
        self.result = result
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "localhost")
        headers.add(name: "Cookie", value: cookie)
        headers.add(name: "X-Remote-User-Id", value: "forged")
        headers.add(name: "Sec-WebSocket-Protocol", value: "first, chosen")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: target, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .head(let head) = unwrapInboundIn(data), !complete {
            complete = true
            result.succeed(head)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !complete {
            complete = true
            result.fail(error)
        }
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !complete {
            complete = true
            result.fail(ChannelError.ioOnClosedChannel)
        }
        context.fireChannelInactive()
    }
}

private final class IngressSocketFrames: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    let result: EventLoopPromise<[WebSocketFrame]>
    private var frames: [WebSocketFrame] = []

    init(result: EventLoopPromise<[WebSocketFrame]>) { self.result = result }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        frames.append(unwrapInboundIn(data))
        if frames.count == 14 { result.succeed(frames) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if frames.count < 14 {
            result.fail(
                NSError(
                    domain: "IngressSocketFrames", code: frames.count,
                    userInfo: [NSLocalizedDescriptionKey: "Received \(frames.map(\.opcode))"]))
        }
        context.fireChannelInactive()
    }
}

private final class IngressSocketFragments: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    let result: EventLoopPromise<Void>
    private var fragments = 0

    init(result: EventLoopPromise<Void>) { self.result = result }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        if frame.opcode == .binary || frame.opcode == .continuation {
            fragments += 1
            if fragments == 2 { result.succeed(()) }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if fragments < 2 { result.fail(ChannelError.ioOnClosedChannel) }
        context.fireChannelInactive()
    }
}

final class SupervisorIngressWebSocketTests: XCTestCase {
    func testPrivateSocketAuthorizationAndFrameRelay() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-ingress-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let capture = IngressSocketCapture()
        let app = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            let upgrader = NIOWebSocketServerUpgrader(
                maxFrameSize: 16 * 1024 * 1024,
                shouldUpgrade: { channel, head in
                    capture.set(head)
                    var headers = HTTPHeaders()
                    headers.add(name: "Sec-WebSocket-Protocol", value: "chosen")
                    return channel.eventLoop.makeSucceededFuture(headers)
                },
                upgradePipelineHandler: { channel, _ in
                    channel.pipeline.addHandler(IngressSocketEcho())
                })
            return channel.pipeline.configureHTTPServerPipeline(
                withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
            )
        }.bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(app.localAddress?.port)
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let guest = IngressSocketGuest()
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in guest },
            report: { _ in })
        let user = SupervisorIngressUser(
            id: "verified", name: nil, username: nil, groups: [],
            active: true, admin: true)
        let ingress = SupervisorIngress { id in id == user.id ? user : nil }
        await ingress.attach(runtime)
        let definition = try SupervisorAppDefinition(
            slug: "core_editor",
            configuration: [
                "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
                "ingress": true, "ingress_port": port,
            ])
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        try await registry.register(record)
        try await runtime.activate()
        try await runtime.start(record.slug)
        let current = try await registry.get(record.slug)
        let ingressURL = try await ingress.url(for: XCTUnwrap(current))
        let path =
            try XCTUnwrap(ingressURL)
            .replacingOccurrences(of: "/api/hassio_ingress/", with: "/ingress/") + "socket?key=value"
        let sessionResponse = await ingress.response(
            to: SupervisorHTTPRequest(
                method: "POST", target: "/ingress/session", range: nil, body: Data(#"{"user_id":"verified"}"#.utf8)
            ))
        guard case .data(let data) = sessionResponse.body,
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let info = json["data"] as? [String: Any], let session = info["session"] as? String
        else {
            throw CocoaError(.coderInvalidValue)
        }
        let transport = try await SupervisorHTTPTransport.startPrivateSocket(directory: directory, ingress: ingress) {
            await ingress.response(to: $0)
        }
        do {
            let loop = group.next()
            let denied = loop.makePromise(of: HTTPResponseHead.self)
            let deniedClient = IngressSocketClient(target: path, cookie: "ingress_session=invalid", result: denied)
            let deniedUpgrader = NIOWebSocketClientUpgrader { channel, response in
                denied.succeed(response)
                return channel.eventLoop.makeSucceededFuture(())
            }
            let deniedConfiguration: NIOHTTPClientUpgradeSendableConfiguration = (
                upgraders: [deniedUpgrader],
                completionHandler: { context in
                    context.pipeline.removeHandler(deniedClient, promise: nil)
                }
            )
            let deniedConnection = try await ClientBootstrap(group: group).channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers(
                    leftOverBytesStrategy: .forwardBytes, withClientUpgrade: deniedConfiguration
                ).flatMap {
                    channel.pipeline.addHandler(deniedClient)
                }
            }.connect(unixDomainSocketPath: directory.appendingPathComponent("supervisor.sock").path).get()
            let deniedTimeout = loop.scheduleTask(in: .seconds(5)) { deniedConnection.close(promise: nil) }
            do {
                let denial = try await denied.futureResult.get()
                XCTAssertNotEqual(denial.status, .switchingProtocols)
            } catch ChannelError.ioOnClosedChannel {}
            XCTAssertNil(capture.get())
            deniedTimeout.cancel()
            try? await deniedConnection.close().get()
            let handshake = loop.makePromise(of: HTTPResponseHead.self)
            let received = loop.makePromise(of: [WebSocketFrame].self)
            let client = IngressSocketClient(
                target: path, cookie: "ingress_session=\(session); app=value",
                result: handshake)
            let upgrader = NIOWebSocketClientUpgrader(maxFrameSize: 16 * 1024 * 1024) { channel, response in
                handshake.succeed(response)
                return channel.pipeline.addHandler(IngressSocketFrames(result: received))
            }
            let configuration: NIOHTTPClientUpgradeSendableConfiguration = (
                upgraders: [upgrader],
                completionHandler: { context in
                    context.pipeline.removeHandler(client, promise: nil)
                }
            )
            let connection = try await ClientBootstrap(group: group).channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers(
                    leftOverBytesStrategy: .forwardBytes, withClientUpgrade: configuration
                ).flatMap {
                    channel.pipeline.addHandler(client)
                }
            }.connect(unixDomainSocketPath: directory.appendingPathComponent("supervisor.sock").path).get()
            let timeout = loop.scheduleTask(in: .seconds(5)) { connection.close(promise: nil) }
            let response = try await handshake.futureResult.get()
            XCTAssertEqual(response.status, .switchingProtocols)
            XCTAssertEqual(response.headers["sec-websocket-protocol"], ["chosen"])
            let captured = try XCTUnwrap(capture.get())
            XCTAssertEqual(captured.uri, "/socket?key=value")
            XCTAssertEqual(captured.headers["cookie"], ["app=value"])
            XCTAssertEqual(captured.headers["x-remote-user-id"], ["verified"])
            for (opcode, fin, payload) in [
                (WebSocketOpcode.text, false, "hel"),
                (.continuation, true, "lo"), (.binary, true, "bytes"),
                (.ping, true, "ping"),
            ] {
                var buffer = connection.allocator.buffer(capacity: payload.utf8.count)
                buffer.writeString(payload)
                try await connection.writeAndFlush(
                    WebSocketFrame(
                        fin: fin, opcode: opcode,
                        maskKey: .random(), data: buffer)
                ).get()
            }
            for _ in 0..<8 {
                var buffer = connection.allocator.buffer(capacity: 512 * 1024)
                buffer.writeRepeatingByte(0x61, count: 512 * 1024)
                try await connection.writeAndFlush(
                    WebSocketFrame(
                        fin: true, opcode: .binary,
                        maskKey: .random(), data: buffer)
                ).get()
            }
            let close = WebSocketFrame(
                fin: true, opcode: .connectionClose, maskKey: .random(),
                data: connection.allocator.buffer(capacity: 0))
            try await connection.writeAndFlush(close).get()
            let frames = try await received.futureResult.get()
            XCTAssertEqual(frames.prefix(5).map(\.opcode), [.text, .text, .continuation, .binary, .ping])
            XCTAssertEqual(frames.prefix(5).map(\.fin), [true, false, true, true, true])
            XCTAssertEqual(
                frames.prefix(5).map { String(buffer: $0.unmaskedData) },
                ["ready", "hel", "lo", "bytes", "ping"])
            XCTAssertTrue(
                frames[5..<13].allSatisfy {
                    $0.opcode == .binary && $0.unmaskedData.readableBytes == 512 * 1024
                        && $0.unmaskedData.readableBytesView.allSatisfy { $0 == 0x61 }
                })
            XCTAssertEqual(frames.last?.opcode, .connectionClose)
            XCTAssertTrue(frames.allSatisfy { $0.maskKey == nil })
            timeout.cancel()
            try await connection.closeFuture.get()
            let limitHandshake = loop.makePromise(of: HTTPResponseHead.self)
            let limitReceived = loop.makePromise(of: Void.self)
            let limitClient = IngressSocketClient(
                target: path, cookie: "ingress_session=\(session)",
                result: limitHandshake)
            let limitUpgrader = NIOWebSocketClientUpgrader(maxFrameSize: 16 * 1024 * 1024) { channel, response in
                limitHandshake.succeed(response)
                return channel.pipeline.addHandler(IngressSocketFragments(result: limitReceived))
            }
            let limitConfiguration: NIOHTTPClientUpgradeSendableConfiguration = (
                upgraders: [limitUpgrader],
                completionHandler: { context in
                    context.pipeline.removeHandler(limitClient, promise: nil)
                }
            )
            let limitConnection = try await ClientBootstrap(group: group).channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers(
                    leftOverBytesStrategy: .forwardBytes, withClientUpgrade: limitConfiguration
                ).flatMap {
                    channel.pipeline.addHandler(limitClient)
                }
            }.connect(unixDomainSocketPath: directory.appendingPathComponent("supervisor.sock").path).get()
            let limitTimeout = loop.scheduleTask(in: .seconds(15)) { limitConnection.close(promise: nil) }
            let limitResponse = try await limitHandshake.futureResult.get()
            XCTAssertEqual(limitResponse.status, .switchingProtocols)
            for opcode in [WebSocketOpcode.binary, .continuation] {
                var buffer = limitConnection.allocator.buffer(capacity: 8 * 1024 * 1024)
                buffer.writeRepeatingByte(0x61, count: 8 * 1024 * 1024)
                try await limitConnection.writeAndFlush(
                    WebSocketFrame(
                        fin: false, opcode: opcode,
                        maskKey: .random(), data: buffer)
                ).get()
            }
            try await limitReceived.futureResult.get()
            XCTAssertTrue(limitConnection.isActive)
            var excess = limitConnection.allocator.buffer(capacity: 1)
            excess.writeInteger(UInt8(0x61))
            try await limitConnection.writeAndFlush(
                WebSocketFrame(
                    fin: true, opcode: .continuation,
                    maskKey: .random(), data: excess)
            ).get()
            let limitStarted = Date()
            try await limitConnection.closeFuture.get()
            XCTAssertLessThan(Date().timeIntervalSince(limitStarted), 10)
            limitTimeout.cancel()
            try await app.close().get()
            let failedHandshake = loop.makePromise(of: HTTPResponseHead.self)
            let failedClient = IngressSocketClient(
                target: path, cookie: "ingress_session=\(session)",
                result: failedHandshake)
            let failedUpgrader = NIOWebSocketClientUpgrader { channel, response in
                failedHandshake.succeed(response)
                return channel.eventLoop.makeSucceededFuture(())
            }
            let failedConfiguration: NIOHTTPClientUpgradeSendableConfiguration = (
                upgraders: [failedUpgrader],
                completionHandler: { context in
                    context.pipeline.removeHandler(failedClient, promise: nil)
                }
            )
            let failedConnection = try await ClientBootstrap(group: group).channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers(
                    leftOverBytesStrategy: .forwardBytes, withClientUpgrade: failedConfiguration
                ).flatMap {
                    channel.pipeline.addHandler(failedClient)
                }
            }.connect(unixDomainSocketPath: directory.appendingPathComponent("supervisor.sock").path).get()
            let failureStarted = Date()
            let failedTimeout = loop.scheduleTask(in: .seconds(5)) { failedConnection.close(promise: nil) }
            do {
                let failure = try await failedHandshake.futureResult.get()
                XCTAssertNotEqual(failure.status, .switchingProtocols)
            } catch ChannelError.ioOnClosedChannel {}
            XCTAssertLessThan(Date().timeIntervalSince(failureStarted), 4)
            failedTimeout.cancel()
            try? await failedConnection.close().get()
            try await transport.stop()
            try await runtime.suspend()
            try await group.shutdownGracefully()
        } catch {
            try? await transport.stop()
            try? await runtime.suspend()
            try? await app.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }
}
