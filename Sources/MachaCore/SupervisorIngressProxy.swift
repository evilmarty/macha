import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

enum SupervisorIngressProxyError: Error {
    case invalidRequest
    case invalidResponse
    case responseTooLarge
}

final class SupervisorIngressProxy: Sendable {
    static let hopByHopHeaders: Set<String> = [
        "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
        "te", "trailers", "transfer-encoding", "upgrade",
    ]

    private static let excludedRequestHeaders: Set<String> = hopByHopHeaders.union([
        "host", "content-length", "content-type", "accept", "range",
        "x-supervisor-token", "x-hassio-key",
        "x-ingress-path", "x-forwarded-prefix",
        "x-remote-user-id", "x-remote-user-name", "x-remote-user-display-name", "x-remote-user-groups",
    ])

    private static let excludedResponseHeaders: Set<String> = hopByHopHeaders.union([
        "content-type", "content-length",
    ])

    func forward(
        _ request: SupervisorHTTPRequest, address: String, port: UInt16,
        path: String, query: String?, token: String,
        user: SupervisorIngressUser
    ) async throws -> SupervisorHTTPResponse {
        var parsed = in_addr()
        guard inet_pton(AF_INET, address, &parsed) == 1, parsed.s_addr != 0,
            ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"].contains(request.method)
        else {
            throw SupervisorIngressProxyError.invalidRequest
        }
        let uri = path + (query.map { "?\($0)" } ?? "")
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let promise = loop.makePromise(of: SupervisorHTTPResponse.self)
        let handler = IngressProxyResponseHandler(method: request.method, result: promise)
        let channel = try await ClientBootstrap(group: loop)
            .connectTimeout(.seconds(10))
            .channelOption(ChannelOptions.maxMessagesPerRead, value: 1)
            .channelOption(
                ChannelOptions.recvAllocator,
                value: FixedSizeRecvByteBufferAllocator(capacity: 64 * 1024)
            )
            .channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers().flatMap {
                    channel.pipeline.addHandler(handler)
                }
            }
            .connect(host: address, port: Int(port)).get()
        do {
            var headers = HTTPHeaders()
            headers.add(name: "host", value: "\(address):\(port)")
            headers.add(name: "connection", value: "close")
            if !request.body.isEmpty || ["POST", "PUT", "PATCH"].contains(request.method) {
                headers.add(name: "content-length", value: String(request.body.count))
            }
            if let contentType = request.contentType { headers.add(name: "content-type", value: contentType) }
            if let accept = request.accept { headers.add(name: "accept", value: accept) }
            if let range = request.range { headers.add(name: "range", value: range) }
            for (name, value) in Self.forwardedHeaders(request, token: token, user: user) {
                headers.add(name: name, value: value)
            }
            let head = HTTPRequestHead(
                version: .http1_1, method: HTTPMethod(rawValue: request.method),
                uri: uri, headers: headers)
            try await channel.writeAndFlush(HTTPClientRequestPart.head(head)).get()
            if !request.body.isEmpty {
                var buffer = channel.allocator.buffer(capacity: request.body.count)
                buffer.writeBytes(request.body)
                try await channel.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buffer))).get()
            }
            try await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
            return try await promise.futureResult.get()
        } catch {
            channel.close(promise: nil)
            throw error
        }
    }

    static func forwardedHeaders(
        _ request: SupervisorHTTPRequest, token: String,
        user: SupervisorIngressUser
    ) -> [String: String] {
        var headers: [String: String] = [:]
        for (rawName, value) in request.forwardHeaders {
            let name = rawName.lowercased()
            guard !excludedRequestHeaders.contains(name) else { continue }
            if name == "cookie" {
                let appCookies = value.split(separator: ";").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }.filter { !$0.hasPrefix("ingress_session=") }.joined(separator: "; ")
                if !appCookies.isEmpty { headers["cookie"] = appCookies }
            } else {
                headers[name] = value
            }
        }
        let ingressPath = "/api/hassio_ingress/\(token)"
        headers["x-ingress-path"] = ingressPath
        headers["x-forwarded-prefix"] = ingressPath
        headers["x-remote-user-id"] = user.id
        if let name = user.name { headers["x-remote-user-display-name"] = name }
        if let username = user.username { headers["x-remote-user-name"] = username }
        headers["x-remote-user-groups"] = user.groups.joined(separator: ",")
        return headers
    }

    static func forwardedResponseHeaders(_ upstream: HTTPHeaders, streaming: Bool) -> [String: String] {
        var connectionTokens = Set<String>()
        for value in upstream["connection"] {
            for token in value.split(separator: ",") {
                let normalized = token.trimmingCharacters(in: .whitespaces).lowercased()
                if !normalized.isEmpty { connectionTokens.insert(normalized) }
            }
        }
        var headers: [String: String] = [:]
        for (rawName, value) in upstream {
            let name = rawName.lowercased()
            guard !excludedResponseHeaders.contains(name), !connectionTokens.contains(name) else { continue }
            if let existing = headers[name] {
                headers[name] = "\(existing), \(value)"
            } else {
                headers[name] = value
            }
        }
        if streaming && headers["x-accel-buffering"] == nil {
            headers["x-accel-buffering"] = "no"
        }
        return headers
    }
}

private final class IngressProxyResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let method: String
    private let result: EventLoopPromise<SupervisorHTTPResponse>
    private var head: HTTPResponseHead?
    private var informational = false
    private var bodyless = false
    private var finished = false
    private var bridge: IngressStreamBridge?

    init(method: String, result: EventLoopPromise<SupervisorHTTPResponse>) {
        self.method = method
        self.result = result
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let response):
            guard head == nil, !informational else {
                fail(SupervisorIngressProxyError.invalidResponse, channel: context.channel)
                return
            }
            if (100..<200).contains(response.status.code) {
                guard response.status != .switchingProtocols else {
                    fail(SupervisorIngressProxyError.invalidResponse, channel: context.channel)
                    return
                }
                informational = true
                return
            }
            head = response
            let status = Int(response.status.code)
            let contentType = response.headers["content-type"].first
            if method == "HEAD" || status == 204 || status == 304 {
                bodyless = true
                return
            }
            let channel = context.channel
            channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { [self] error in
                fail(error, channel: channel)
            }
            let bridge = IngressStreamBridge(channel: channel)
            self.bridge = bridge
            let stream = AsyncThrowingStream<Data, Error>(unfolding: {
                try await withTaskCancellationHandler {
                    try await bridge.next()
                } onCancel: {
                    bridge.cancel()
                }
            })
            let headers = SupervisorIngressProxy.forwardedResponseHeaders(response.headers, streaming: true)
            result.succeed(
                SupervisorHTTPResponse(
                    status: status, contentType: contentType,
                    stream: stream, headers: headers))
        case .body(var buffer):
            guard head != nil else {
                fail(SupervisorIngressProxyError.invalidResponse, channel: context.channel)
                return
            }
            if bodyless { return }
            guard let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty else { return }
            bridge?.enqueue(Data(bytes))
        case .end:
            if informational {
                informational = false
                return
            }
            guard let head else {
                fail(SupervisorIngressProxyError.invalidResponse, channel: context.channel)
                return
            }
            finished = true
            if bodyless {
                let headers = SupervisorIngressProxy.forwardedResponseHeaders(head.headers, streaming: false)
                result.succeed(
                    SupervisorHTTPResponse(
                        status: Int(head.status.code),
                        contentType: head.headers["content-type"].first,
                        body: Data(), headers: headers))
            } else {
                bridge?.finish()
            }
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !finished {
            fail(SupervisorIngressProxyError.invalidResponse, channel: context.channel)
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error, channel: context.channel)
    }

    private func fail(_ error: Error, channel: any Channel) {
        guard !finished else { return }
        finished = true
        if let bridge {
            bridge.fail(error)
        } else {
            result.fail(error)
        }
        channel.close(promise: nil)
    }
}

private final class IngressStreamBridge: @unchecked Sendable {
    private let channel: any Channel
    private var chunks: [Data] = []
    private var waiting: CheckedContinuation<Data?, Error>?
    private var ended = false
    private var failure: Error?

    init(channel: any Channel) {
        self.channel = channel
    }

    deinit {
        channel.close(promise: nil)
    }

    func next() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            channel.eventLoop.execute { [self] in
                if !chunks.isEmpty {
                    continuation.resume(returning: chunks.removeFirst())
                } else if let failure {
                    continuation.resume(throwing: failure)
                } else if ended {
                    continuation.resume(returning: nil)
                } else {
                    waiting = continuation
                    channel.read()
                }
            }
        }
    }

    func enqueue(_ data: Data) {
        if let continuation = waiting {
            waiting = nil
            continuation.resume(returning: data)
        } else if !ended && failure == nil {
            chunks.append(data)
        }
    }

    func finish() {
        ended = true
        if let continuation = waiting {
            waiting = nil
            continuation.resume(returning: nil)
        }
    }

    func fail(_ error: Error) {
        guard !ended && failure == nil else { return }
        failure = error
        if let continuation = waiting {
            waiting = nil
            continuation.resume(throwing: error)
        }
    }

    func cancel() {
        channel.eventLoop.execute { [self] in
            ended = true
            chunks.removeAll()
            if let continuation = waiting {
                waiting = nil
                continuation.resume(returning: nil)
            }
            channel.close(promise: nil)
        }
    }
}
