import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest

@testable import MachaCore

final class UploadCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var heads: [HTTPRequestHead] = []
    private var receivedBody = false
    let firstBody: EventLoopPromise<Void>?
    let cancelStarted: EventLoopPromise<Void>?
    let cancelled: EventLoopPromise<Void>?

    init(loop: any EventLoop, observeFirstBody: Bool = false, observeCancellation: Bool = false) {
        firstBody = observeFirstBody ? loop.makePromise(of: Void.self) : nil
        cancelStarted = observeCancellation ? loop.makePromise(of: Void.self) : nil
        cancelled = observeCancellation ? loop.makePromise(of: Void.self) : nil
    }

    func add(_ head: HTTPRequestHead) {
        lock.lock()
        heads.append(head)
        lock.unlock()
    }

    func snapshot() -> [HTTPRequestHead] {
        lock.lock()
        defer { lock.unlock() }
        return heads
    }

    func signalBody() {
        lock.lock()
        let first = !receivedBody
        receivedBody = true
        lock.unlock()
        if first { firstBody?.succeed(()) }
    }

    func finish(error: any Error) {
        firstBody?.fail(error)
        cancelStarted?.fail(error)
        cancelled?.fail(error)
    }
}

final class UploadApp: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let capture: UploadCapture
    private var bytes = 0
    private var checksum: UInt64 = 0
    private var signalled = false
    private var ended = false
    private var earlyResponse = false
    private var cancellationTest = false

    init(capture: UploadCapture) { self.capture = capture }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            capture.add(head)
            cancellationTest = head.uri.hasPrefix("/cancel")
            if head.uri.hasPrefix("/fail") {
                context.close(promise: nil)
                return
            }
            if head.uri.hasPrefix("/reject") {
                earlyResponse = true
                var headers = HTTPHeaders()
                headers.add(name: "content-length", value: "0")
                context.write(
                    wrapOutboundOut(
                        .head(
                            HTTPResponseHead(
                                version: .http1_1, status: .forbidden,
                                headers: headers))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            }
        case .body(let buffer):
            bytes += buffer.readableBytes
            checksum += buffer.withUnsafeReadableBytes { raw in
                var sum: UInt64 = 0
                for byte in raw { sum &+= UInt64(byte) }
                return sum
            }
            if !signalled {
                signalled = true
                capture.signalBody()
                if cancellationTest { capture.cancelStarted?.succeed(()) }
            }
        case .end:
            ended = true
            guard !earlyResponse else { return }
            var buffer = context.channel.allocator.buffer(capacity: 32)
            buffer.writeString("\(bytes):\(checksum)")
            var headers = HTTPHeaders()
            headers.add(name: "content-length", value: String(buffer.readableBytes))
            context.write(
                wrapOutboundOut(
                    .head(
                        HTTPResponseHead(
                            version: .http1_1, status: .ok,
                            headers: headers))), promise: nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if signalled && !ended && !earlyResponse { capture.cancelled?.succeed(()) }
        context.fireChannelInactive()
    }
}

private final class UploadClient: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    let result: EventLoopPromise<(Int, String)>
    private var status: Int?
    private var body = ""
    private var finished = false

    init(loop: any EventLoop) { result = loop.makePromise(of: (Int, String).self) }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head): status = Int(head.status.code)
        case .body(var buffer): body += buffer.readString(length: buffer.readableBytes) ?? ""
        case .end:
            guard !finished, let status else { return }
            finished = true
            result.succeed((status, body))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !finished {
            finished = true
            result.fail(ChannelError.ioOnClosedChannel)
        }
        context.fireChannelInactive()
    }
}

final class SupervisorIngressUploadTests: XCTestCase {
    func testAuthenticatedStreamingAndNonStreamingLimits() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-upload-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let loop = group.next()
        let capture = UploadCapture(loop: loop, observeFirstBody: true, observeCancellation: true)
        let firstBody = try XCTUnwrap(capture.firstBody)
        let cancelStarted = try XCTUnwrap(capture.cancelStarted)
        let cancelFinished = try XCTUnwrap(capture.cancelled)
        let app = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.pipeline.configureHTTPServerPipeline().flatMap {
                channel.pipeline.addHandler(UploadApp(capture: capture))
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(app.localAddress?.port)
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let runtime = SupervisorAppRuntime(
            registry: registry, data: data, launch: { _, _ in IngressSocketGuest() },
            report: { _ in })
        let user = SupervisorIngressUser(
            id: "verified", name: nil, username: nil, groups: [],
            active: true, admin: true)
        let ingress = SupervisorIngress { id in id == user.id ? user : nil }
        await ingress.attach(runtime)
        var paths: [String: String] = [:]
        for (slug, streaming) in [("stream", true), ("buffered", false)] {
            let definition = try SupervisorAppDefinition(
                slug: slug,
                configuration: [
                    "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
                    "ingress": true, "ingress_stream": streaming, "ingress_port": port,
                ])
            try await registry.register(definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64)))
        }
        try await runtime.activate()
        for slug in ["stream", "buffered"] {
            try await runtime.start(slug)
            let record = try await registry.get(slug)
            let url = try await ingress.url(for: XCTUnwrap(record))
            paths[slug] =
                try XCTUnwrap(url).replacingOccurrences(of: "/api/hassio_ingress/", with: "/ingress/")
                + "upload?item=one"
        }
        let sessionResponse = await ingress.response(
            to: SupervisorHTTPRequest(
                method: "POST", target: "/ingress/session", range: nil, body: Data(#"{"user_id":"verified"}"#.utf8)
            ))
        guard case .data(let sessionData) = sessionResponse.body,
            let json = try JSONSerialization.jsonObject(with: sessionData) as? [String: Any],
            let info = json["data"] as? [String: Any], let session = info["session"] as? String
        else {
            throw CocoaError(.coderInvalidValue)
        }
        let transport = try await SupervisorHTTPTransport.startPrivateSocket(directory: directory, ingress: ingress) {
            await ingress.response(to: $0)
        }
        let socket = directory.appendingPathComponent("supervisor.sock").path
        do {
            func connect() async throws -> (any Channel, UploadClient) {
                let client = UploadClient(loop: loop)
                let channel = try await ClientBootstrap(group: group).channelInitializer { channel in
                    channel.pipeline.addHTTPClientHandlers().flatMap { channel.pipeline.addHandler(client) }
                }.connect(unixDomainSocketPath: socket).get()
                return (channel, client)
            }
            func head(_ path: String, cookie: String, length: Int?) -> HTTPRequestHead {
                var headers = HTTPHeaders()
                headers.add(name: "host", value: "localhost")
                headers.add(name: "cookie", value: cookie)
                headers.add(name: "x-remote-user-id", value: "forged")
                if let length {
                    headers.add(name: "content-length", value: String(length))
                } else {
                    headers.add(name: "transfer-encoding", value: "chunked")
                }
                return HTTPRequestHead(version: .http1_1, method: .POST, uri: path, headers: headers)
            }
            let streamPath = try XCTUnwrap(paths["stream"])
            let (denied, deniedClient) = try await connect()
            try await denied.writeAndFlush(
                HTTPClientRequestPart.head(
                    head(
                        streamPath, cookie: "ingress_session=invalid", length: 20
                    ))
            ).get()
            let deniedResponse = try await deniedClient.result.futureResult.get()
            XCTAssertEqual(deniedResponse.0, 401)
            XCTAssertTrue(capture.snapshot().isEmpty)
            try? await denied.close().get()

            let total = 17 * 1024 * 1024 + 19
            let (channel, client) = try await connect()
            let deadline = loop.scheduleTask(in: .seconds(15)) { channel.close(promise: nil) }
            try await channel.writeAndFlush(
                HTTPClientRequestPart.head(
                    head(
                        streamPath, cookie: "ingress_session=\(session); app=value", length: total
                    ))
            ).get()
            var first = channel.allocator.buffer(capacity: 19)
            first.writeRepeatingByte(65, count: 19)
            try await channel.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(first))).get()
            let firstTimeout = loop.scheduleTask(in: .seconds(5)) {
                firstBody.fail(ChannelError.connectTimeout(.seconds(5)))
            }
            firstBody.futureResult.whenComplete { _ in firstTimeout.cancel() }
            try await firstBody.futureResult.get()
            for _ in 0..<(17 * 16) {
                var buffer = channel.allocator.buffer(capacity: 64 * 1024)
                buffer.writeRepeatingByte(65, count: 64 * 1024)
                try await channel.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buffer))).get()
            }
            try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
            let response = try await client.result.futureResult.get()
            deadline.cancel()
            XCTAssertEqual(response.0, 200)
            XCTAssertEqual(response.1, "\(total):\(total * 65)")
            let captured = try XCTUnwrap(capture.snapshot().first)
            XCTAssertEqual(captured.uri, "/upload?item=one")
            XCTAssertEqual(captured.headers["cookie"], ["app=value"])
            XCTAssertEqual(captured.headers["x-remote-user-id"], ["verified"])
            try? await channel.close().get()

            let (chunked, chunkedClient) = try await connect()
            let chunkedDeadline = loop.scheduleTask(in: .seconds(15)) { chunked.close(promise: nil) }
            try await chunked.writeAndFlush(
                HTTPClientRequestPart.head(
                    head(
                        streamPath, cookie: "ingress_session=\(session)", length: nil
                    ))
            ).get()
            var chunk = chunked.allocator.buffer(capacity: 8)
            chunk.writeString("chunked!")
            try await chunked.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(chunk))).get()
            try await chunked.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
            let chunkedResponse = try await chunkedClient.result.futureResult.get()
            chunkedDeadline.cancel()
            XCTAssertEqual(chunkedResponse.0, 200)
            XCTAssertEqual(chunkedResponse.1, "8:771")
            try? await chunked.close().get()

            let (empty, emptyClient) = try await connect()
            let emptyDeadline = loop.scheduleTask(in: .seconds(5)) { empty.close(promise: nil) }
            try await empty.writeAndFlush(
                HTTPClientRequestPart.head(
                    head(
                        streamPath, cookie: "ingress_session=\(session)", length: 0
                    ))
            ).get()
            try await empty.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
            let emptyResponse = try await emptyClient.result.futureResult.get()
            emptyDeadline.cancel()
            XCTAssertEqual(emptyResponse.0, 200)
            XCTAssertEqual(emptyResponse.1, "0:0")
            try? await empty.close().get()

            let (early, earlyClient) = try await connect()
            let earlyDeadline = loop.scheduleTask(in: .seconds(5)) { early.close(promise: nil) }
            let rejectPath = streamPath.replacingOccurrences(of: "upload?item=one", with: "reject")
            try await early.writeAndFlush(
                HTTPClientRequestPart.head(
                    head(
                        rejectPath, cookie: "ingress_session=\(session)", length: total
                    ))
            ).get()
            let earlyResponse = try await earlyClient.result.futureResult.get()
            earlyDeadline.cancel()
            XCTAssertEqual(earlyResponse.0, 403)
            try? await early.close().get()

            let (failed, failedClient) = try await connect()
            let failedDeadline = loop.scheduleTask(in: .seconds(5)) { failed.close(promise: nil) }
            try await failed.writeAndFlush(
                HTTPClientRequestPart.head(
                    head(
                        streamPath.replacingOccurrences(of: "upload?item=one", with: "fail"),
                        cookie: "ingress_session=\(session)", length: total
                    ))
            ).get()
            let failedResponse = try await failedClient.result.futureResult.get()
            failedDeadline.cancel()
            XCTAssertEqual(failedResponse.0, 502)
            try? await failed.close().get()

            let (cancelled, _) = try await connect()
            let cancelDeadline = loop.scheduleTask(in: .seconds(5)) { cancelled.close(promise: nil) }
            try await cancelled.writeAndFlush(
                HTTPClientRequestPart.head(
                    head(
                        streamPath.replacingOccurrences(of: "upload?item=one", with: "cancel"),
                        cookie: "ingress_session=\(session)", length: total
                    ))
            ).get()
            var partial = cancelled.allocator.buffer(capacity: 7)
            partial.writeString("partial")
            try await cancelled.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(partial))).get()
            let startTimeout = loop.scheduleTask(in: .seconds(5)) {
                cancelStarted.fail(ChannelError.connectTimeout(.seconds(5)))
            }
            cancelStarted.futureResult.whenComplete { _ in startTimeout.cancel() }
            try await cancelStarted.futureResult.get()
            try await cancelled.close().get()
            let endTimeout = loop.scheduleTask(in: .seconds(5)) {
                cancelFinished.fail(ChannelError.connectTimeout(.seconds(5)))
            }
            cancelFinished.futureResult.whenComplete { _ in endTimeout.cancel() }
            try await cancelFinished.futureResult.get()
            cancelDeadline.cancel()

            let (buffered, bufferedClient) = try await connect()
            try await buffered.writeAndFlush(
                HTTPClientRequestPart.head(
                    head(
                        try XCTUnwrap(paths["buffered"]), cookie: "ingress_session=\(session)", length: total
                    ))
            ).get()
            let bufferedResponse = try await bufferedClient.result.futureResult.get()
            XCTAssertEqual(bufferedResponse.0, 413)
            try? await buffered.close().get()

            try await transport.stop()
            try await runtime.suspend()
            try await app.close().get()
            capture.finish(error: CancellationError())
            try await group.shutdownGracefully()
        } catch {
            try? await transport.stop()
            try? await runtime.suspend()
            try? await app.close().get()
            capture.finish(error: error)
            try? await group.shutdownGracefully()
            throw error
        }
    }
}
