import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

struct SupervisorIngressWebSocketConfiguration: Sendable {
    let ingress: SupervisorIngress
    private let pending = IngressWebSocketPending()

    func upgrader() -> NIOWebSocketServerUpgrader {
        NIOWebSocketServerUpgrader(
            maxFrameSize: 16 * 1024 * 1024,
            shouldUpgrade: { channel, head in
                let excluded: Set<String> = SupervisorIngressProxy.hopByHopHeaders.union([
                    "host", "content-length", "sec-websocket-key", "sec-websocket-version",
                    "sec-websocket-protocol", "sec-websocket-extensions",
                    "x-supervisor-token", "x-hassio-key",
                ])
                guard head.method == .GET, head.uri.utf8.count <= 4096,
                    head.headers["content-length"].isEmpty || head.headers["content-length"] == ["0"],
                    head.headers["transfer-encoding"].isEmpty,
                    let protocols = Self.protocols(head.headers["sec-websocket-protocol"])
                else {
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
                var headers: [String: String] = [:]
                for (rawName, value) in head.headers {
                    let name = rawName.lowercased()
                    guard !excluded.contains(name) else { continue }
                    if let existing = headers[name] {
                        headers[name] = name == "cookie" ? "\(existing); \(value)" : "\(existing), \(value)"
                    } else {
                        headers[name] = value
                    }
                }
                let request = SupervisorHTTPRequest(
                    method: "GET", target: head.uri, range: nil, body: Data(),
                    upgrade: "websocket", forwardHeaders: headers)
                let result = channel.eventLoop.makePromise(of: HTTPHeaders?.self)
                let task = Task {
                    do {
                        let destination = try await ingress.authorize(request)
                        channel.eventLoop.execute {
                            guard channel.isActive else {
                                result.succeed(nil)
                                return
                            }
                            let link = IngressWebSocketLink(
                                downstream: channel, request: request,
                                destination: destination, protocols: protocols,
                                ready: { link, headers in
                                    pending.insert(link, for: channel)
                                    result.succeed(headers)
                                },
                                failed: {
                                    UnifiedLogging.supervisor.error(
                                        "ingress WebSocket upstream connection or handshake failed")
                                    result.succeed(nil)
                                })
                            link.connect()
                        }
                    } catch is SupervisorIngressError {
                        channel.eventLoop.execute { result.succeed(nil) }
                    } catch {
                        UnifiedLogging.supervisor.error("ingress WebSocket authorization failed")
                        channel.eventLoop.execute { result.succeed(nil) }
                    }
                }
                channel.closeFuture.whenComplete { _ in task.cancel() }
                return result.futureResult
            },
            upgradePipelineHandler: { channel, _ in
                guard let link = pending.remove(for: channel) else {
                    return channel.eventLoop.makeFailedFuture(SupervisorIngressError.unavailable)
                }
                return link.attachDownstream()
            })
    }

    private static func protocols(_ values: [String]) -> [String]? {
        let tokens = values.flatMap { $0.split(separator: ",", omittingEmptySubsequences: false) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard tokens.count <= 32, Set(tokens).count == tokens.count,
            tokens.allSatisfy({
                !$0.isEmpty && $0.utf8.count <= 128
                    && $0.utf8.allSatisfy {
                        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                            || [33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126].contains($0)
                    }
            })
        else { return nil }
        return tokens
    }
}

private final class IngressWebSocketPending: @unchecked Sendable {
    private let lock = NSLock()
    private var links: [ObjectIdentifier: IngressWebSocketLink] = [:]

    func insert(_ link: IngressWebSocketLink, for channel: any Channel) {
        lock.lock()
        links[ObjectIdentifier(channel)] = link
        lock.unlock()
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.remove(for: channel)?.close()
        }
    }

    @discardableResult
    func remove(for channel: any Channel) -> IngressWebSocketLink? {
        lock.lock()
        defer { lock.unlock() }
        return links.removeValue(forKey: ObjectIdentifier(channel))
    }
}

// All link state is accessed on the shared event loop of the two channels.
private final class IngressWebSocketLink: @unchecked Sendable {
    private let downstream: any Channel
    private let request: SupervisorHTTPRequest
    private let destination: SupervisorIngress.Destination
    private let protocols: [String]
    private let ready: @Sendable (IngressWebSocketLink, HTTPHeaders) -> Void
    private let failed: @Sendable () -> Void
    private var upstream: (any Channel)?
    private var handshakeFinished = false
    private var downstreamReady = false
    private var buffered: [WebSocketFrame] = []
    private var bufferedBytes = 0
    private var clientFragmentBytes: Int?
    private var appFragmentBytes: Int?
    private var clientSentClose = false
    private var appSentClose = false
    private var clientPendingBytes = 0
    private var appPendingBytes = 0
    private var closed = false
    private var timeout: Scheduled<Void>?
    private let maximumMessageBytes = 16 * 1024 * 1024

    init(
        downstream: any Channel, request: SupervisorHTTPRequest, destination: SupervisorIngress.Destination,
        protocols: [String], ready: @escaping @Sendable (IngressWebSocketLink, HTTPHeaders) -> Void,
        failed: @escaping @Sendable () -> Void
    ) {
        self.downstream = downstream
        self.request = request
        self.destination = destination
        self.protocols = protocols
        self.ready = ready
        self.failed = failed
        downstream.closeFuture.whenComplete { [weak self] _ in self?.close() }
    }

    func connect() {
        let loop = downstream.eventLoop
        timeout = loop.scheduleTask(in: .seconds(15)) { [weak self] in self?.close() }
        let handshake = IngressWebSocketHandshake(
            link: self, request: request,
            destination: destination, protocols: protocols)
        let upgrader = NIOWebSocketClientUpgrader(maxFrameSize: maximumMessageBytes) { [self] channel, response in
            let selected = response.headers["sec-websocket-protocol"]
            guard selected.count <= 1, selected.first.map({ protocols.contains($0) }) ?? true,
                response.headers["sec-websocket-extensions"].isEmpty
            else {
                close()
                return channel.eventLoop.makeFailedFuture(SupervisorIngressError.invalidRequest)
            }
            return channel.pipeline.addHandler(IngressWebSocketFrames(link: self, fromClient: false)).map {
                self.upstream = channel
                guard !self.closed, self.downstream.isActive else {
                    self.close()
                    return
                }
                self.handshakeFinished = true
                self.timeout?.cancel()
                self.timeout = nil
                var headers = HTTPHeaders()
                if let selected = selected.first { headers.add(name: "Sec-WebSocket-Protocol", value: selected) }
                self.ready(self, headers)
            }
        }
        let upgrade: NIOHTTPClientUpgradeSendableConfiguration = (
            upgraders: [upgrader],
            completionHandler: { context in context.pipeline.removeHandler(handshake, promise: nil) }
        )
        ClientBootstrap(group: loop).connectTimeout(.seconds(10))
            .channelOption(ChannelOptions.maxMessagesPerRead, value: 1).channelInitializer { channel in
                channel.pipeline.addHTTPClientHandlers(
                    leftOverBytesStrategy: .forwardBytes, withClientUpgrade: upgrade
                ).flatMap {
                    channel.pipeline.addHandler(handshake)
                }
            }.connect(host: destination.address, port: Int(destination.port)).whenComplete { [weak self] result in
                guard let self else {
                    if case .success(let channel) = result { channel.close(promise: nil) }
                    return
                }
                switch result {
                case .success(let channel):
                    if self.closed { channel.close(promise: nil) } else { self.upstream = channel }
                case .failure:
                    self.close()
                }
            }
    }

    func attachDownstream() -> EventLoopFuture<Void> {
        guard !closed, upstream?.isActive == true else {
            close()
            return downstream.eventLoop.makeFailedFuture(SupervisorIngressError.unavailable)
        }
        return downstream.pipeline.addHandler(IngressWebSocketFrames(link: self, fromClient: true)).map {
            self.downstreamReady = true
            let frames = self.buffered
            self.buffered.removeAll()
            self.bufferedBytes = 0
            for frame in frames where !self.closed { self.forward(frame, fromClient: false) }
        }
    }

    func forward(_ frame: WebSocketFrame, fromClient: Bool) {
        guard !closed, (frame.maskKey != nil) == fromClient,
            !frame.rsv1, !frame.rsv2, !frame.rsv3,
            !(fromClient ? clientSentClose : appSentClose)
        else {
            close()
            return
        }
        if !fromClient && !downstreamReady {
            let size = frame.unmaskedData.readableBytes
            guard buffered.count < 64, size <= maximumMessageBytes - bufferedBytes else {
                close()
                return
            }
            buffered.append(frame)
            bufferedBytes += size
            return
        }
        guard validFragment(frame, fromClient: fromClient) else {
            close()
            return
        }
        guard let target = fromClient ? upstream : downstream, target.isActive else {
            close()
            return
        }
        let size = frame.unmaskedData.readableBytes + 14
        let pending = fromClient ? clientPendingBytes : appPendingBytes
        guard size <= 2 * maximumMessageBytes - pending else {
            close()
            return
        }
        if fromClient { clientPendingBytes += size } else { appPendingBytes += size }
        if frame.opcode == .connectionClose {
            if fromClient { clientSentClose = true } else { appSentClose = true }
            if timeout == nil {
                timeout = downstream.eventLoop.scheduleTask(in: .seconds(5)) { [weak self] in self?.close() }
            }
        }
        let output = WebSocketFrame(
            fin: frame.fin, opcode: frame.opcode,
            maskKey: fromClient ? .random() : nil, data: frame.unmaskedData)
        target.writeAndFlush(output).whenComplete { [weak self] result in
            guard let self else { return }
            if fromClient { self.clientPendingBytes -= size } else { self.appPendingBytes -= size }
            if case .failure = result { self.close() }
            if frame.opcode == .connectionClose, self.clientSentClose, self.appSentClose {
                self.close()
            }
        }
        if !target.isWritable { writabilityChanged(fromClient: !fromClient) }
    }

    func writabilityChanged(fromClient: Bool) {
        guard !closed, downstreamReady, let upstream else { return }
        let target = fromClient ? downstream : upstream
        let source = fromClient ? upstream : downstream
        source.setOption(ChannelOptions.autoRead, value: target.isWritable).whenFailure { [weak self] _ in
            self?.close()
        }
    }

    private func validFragment(_ frame: WebSocketFrame, fromClient: Bool) -> Bool {
        var current = fromClient ? clientFragmentBytes : appFragmentBytes
        switch frame.opcode {
        case .text, .binary:
            guard current == nil, frame.unmaskedData.readableBytes <= maximumMessageBytes else { return false }
            if !frame.fin { current = frame.unmaskedData.readableBytes }
        case .continuation:
            guard let existing = current, frame.unmaskedData.readableBytes <= maximumMessageBytes - existing else {
                return false
            }
            current = frame.fin ? nil : existing + frame.unmaskedData.readableBytes
        case .ping, .pong, .connectionClose:
            break
        default:
            return false
        }
        if fromClient { clientFragmentBytes = current } else { appFragmentBytes = current }
        return true
    }

    func close() {
        guard !closed else { return }
        closed = true
        timeout?.cancel()
        if !handshakeFinished {
            handshakeFinished = true
            failed()
        }
        upstream?.close(promise: nil)
        if downstreamReady { downstream.close(promise: nil) }
    }
}

private final class IngressWebSocketHandshake: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart
    let link: IngressWebSocketLink
    let request: SupervisorHTTPRequest
    let destination: SupervisorIngress.Destination
    let protocols: [String]

    init(
        link: IngressWebSocketLink, request: SupervisorHTTPRequest,
        destination: SupervisorIngress.Destination, protocols: [String]
    ) {
        self.link = link
        self.request = request
        self.destination = destination
        self.protocols = protocols
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "\(destination.address):\(destination.port)")
        for (name, value) in SupervisorIngressProxy.forwardedHeaders(
            request, token: destination.token,
            user: destination.user)
        {
            headers.add(name: name, value: value)
        }
        if !protocols.isEmpty { headers.add(name: "Sec-WebSocket-Protocol", value: protocols.joined(separator: ", ")) }
        let target = destination.path + (destination.query.map { "?" + $0 } ?? "")
        context.write(
            wrapOutboundOut(
                .head(
                    .init(
                        version: .http1_1, method: .GET, uri: target,
                        headers: headers))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) { link.close() }
    func channelInactive(context: ChannelHandlerContext) {
        link.close()
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { link.close() }
}

private final class IngressWebSocketFrames: ChannelInboundHandler, Sendable {
    typealias InboundIn = WebSocketFrame
    let link: IngressWebSocketLink
    let fromClient: Bool

    init(link: IngressWebSocketLink, fromClient: Bool) {
        self.link = link
        self.fromClient = fromClient
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        link.forward(unwrapInboundIn(data), fromClient: fromClient)
    }

    func channelInactive(context: ChannelHandlerContext) {
        link.close()
        context.fireChannelInactive()
    }
    func channelWritabilityChanged(context: ChannelHandlerContext) {
        link.writabilityChanged(fromClient: fromClient)
        context.fireChannelWritabilityChanged()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { link.close() }
}
