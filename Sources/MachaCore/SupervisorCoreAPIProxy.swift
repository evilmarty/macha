import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

enum SupervisorCoreAPIProxyError: Error {
    case invalidRequest
    case invalidResponse
    case responseTooLarge
    case timeout
}

final class SupervisorCoreAPIProxy: Sendable {
    private let socket: URL
    private let group: MultiThreadedEventLoopGroup

    init(socket: URL) {
        self.socket = socket
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        do {
            return try await perform(request)
        } catch {
            UnifiedLogging.supervisor.error(
                "Core API proxy request failed: \(error.localizedDescription, privacy: .public)")
            return .error(502, "Home Assistant API request failed")
        }
    }

    func stop() async throws {
        try await group.shutdownGracefully()
    }

    private static let excludedRequestHeaders: Set<String> = SupervisorIngressProxy.hopByHopHeaders.union([
        "host", "content-length", "content-type", "accept",
        "authorization", "x-supervisor-token", "x-hassio-key",
    ])

    private func perform(_ request: SupervisorHTTPRequest) async throws -> SupervisorHTTPResponse {
        guard request.target.hasPrefix("/api/"), request.target.utf8.count <= 4096,
            ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"].contains(request.method),
            request.contentType.map(Self.validHeader) ?? true,
            request.accept.map(Self.validHeader) ?? true
        else {
            throw SupervisorCoreAPIProxyError.invalidRequest
        }
        var forwardedHeaders: [(String, String)] = []
        for (rawName, value) in request.forwardHeaders {
            let name = rawName.lowercased()
            guard !Self.excludedRequestHeaders.contains(name) else { continue }
            guard Self.validHeaderName(name), Self.validHeader(value) else {
                throw SupervisorCoreAPIProxyError.invalidRequest
            }
            forwardedHeaders.append((name, value))
        }
        let loop = group.next()
        let result = loop.makePromise(of: SupervisorHTTPResponse.self)
        let handler = CoreAPIResponseHandler(result: result)
        let channel = try await ClientBootstrap(group: loop)
            .channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers().flatMap {
                    channel.pipeline.addHandler(handler)
                }
            }
            .connect(unixDomainSocketPath: socket.path).get()
        do {
            var headers = HTTPHeaders()
            headers.add(name: "Host", value: "localhost")
            headers.add(name: "Connection", value: "close")
            headers.add(name: "Content-Length", value: String(request.body.count))
            if let contentType = request.contentType { headers.add(name: "Content-Type", value: contentType) }
            if let accept = request.accept { headers.add(name: "Accept", value: accept) }
            for (name, value) in forwardedHeaders { headers.add(name: name, value: value) }
            let head = HTTPRequestHead(
                version: .http1_1, method: HTTPMethod(rawValue: request.method),
                uri: request.target, headers: headers)
            try await channel.writeAndFlush(HTTPClientRequestPart.head(head)).get()
            if !request.body.isEmpty {
                var buffer = channel.allocator.buffer(capacity: request.body.count)
                buffer.writeBytes(request.body)
                try await channel.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buffer))).get()
            }
            try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
            let response = try await result.futureResult.get()
            if case .data = response.body {
                do { try await channel.close().get() } catch ChannelError.alreadyClosed {}
            }
            return response
        } catch {
            let original = error
            do { try await channel.close().get() } catch ChannelError.alreadyClosed {} catch {
                throw RuntimeError.cleanup(
                    "\(original.localizedDescription); Core connection cleanup failed: \(error.localizedDescription)")
            }
            throw original
        }
    }

    private static func validHeaderName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 256
            && name.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126].contains($0)
            }
    }

    private static func validHeader(_ value: String) -> Bool {
        value.utf8.count <= 4096 && value.utf8.allSatisfy { $0 == 9 || (32...126).contains($0) }
    }
}

private final class CoreAPIResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let result: EventLoopPromise<SupervisorHTTPResponse>
    private var head: HTTPResponseHead?
    private var body = Data()
    private var complete = false
    private var timeout: Scheduled<Void>?
    private var stream: AsyncThrowingStream<Data, Error>.Continuation?

    init(result: EventLoopPromise<SupervisorHTTPResponse>) {
        self.result = result
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        timeout = context.eventLoop.scheduleTask(in: .seconds(30)) { [self] in
            fail(SupervisorCoreAPIProxyError.timeout, channel: channel)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let response):
            guard head == nil, response.status.code >= 200 else {
                fail(SupervisorCoreAPIProxyError.invalidResponse, channel: context.channel)
                return
            }
            head = response
            let contentType = response.headers["content-type"].first
            let forwarded = SupervisorIngressProxy.forwardedResponseHeaders(response.headers, streaming: false)
            if contentType?.lowercased().split(separator: ";", maxSplits: 1).first == "text/event-stream" {
                timeout?.cancel()
                let channel = context.channel
                let sequence = AsyncThrowingStream<Data, Error>(bufferingPolicy: .bufferingOldest(16)) { continuation in
                    stream = continuation
                    continuation.onTermination = { _ in channel.close(promise: nil) }
                }
                result.succeed(
                    SupervisorHTTPResponse(
                        status: Int(response.status.code),
                        contentType: contentType, stream: sequence, headers: forwarded))
            }
        case .body(var buffer):
            guard head != nil,
                let bytes = buffer.readBytes(length: buffer.readableBytes)
            else {
                fail(SupervisorCoreAPIProxyError.invalidResponse, channel: context.channel)
                return
            }
            if let stream {
                if case .dropped = stream.yield(Data(bytes)) {
                    fail(SupervisorCoreAPIProxyError.responseTooLarge, channel: context.channel)
                }
                return
            }
            guard bytes.count <= 16 * 1024 * 1024 - body.count else {
                fail(SupervisorCoreAPIProxyError.responseTooLarge, channel: context.channel)
                return
            }
            body.append(contentsOf: bytes)
        case .end:
            guard let head else {
                fail(SupervisorCoreAPIProxyError.invalidResponse, channel: context.channel)
                return
            }
            complete = true
            timeout?.cancel()
            if let stream {
                stream.finish()
                context.close(promise: nil)
                return
            }
            result.succeed(
                SupervisorHTTPResponse(
                    status: Int(head.status.code),
                    contentType: head.headers["content-type"].first,
                    body: body,
                    headers: SupervisorIngressProxy.forwardedResponseHeaders(head.headers, streaming: false)
                ))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(SupervisorCoreAPIProxyError.invalidResponse, channel: context.channel)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error, channel: context.channel)
    }

    private func fail(_ error: Error, channel: any Channel) {
        guard !complete else { return }
        complete = true
        timeout?.cancel()
        if let stream {
            stream.finish(throwing: error)
        } else {
            result.fail(error)
        }
        channel.close(promise: nil)
    }
}
