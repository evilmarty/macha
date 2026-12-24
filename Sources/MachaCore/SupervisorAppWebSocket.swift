import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

struct SupervisorAppWebSocketConfiguration: Sendable {
    static let maximumMessageBytes = 16 * 1024 * 1024
    private static let allowedPaths: Set<String> = [
        "/core/websocket", "/homeassistant/websocket",
        "/core/api/websocket", "/homeassistant/api/websocket",
    ]

    let guest: String
    let token: String
    let socket: URL
    var coreVersion: @Sendable () async -> String = { CoreVersion.minimumSupportedString }
    var heartbeatInterval: TimeAmount = .seconds(30)

    func upgrader() -> NIOWebSocketServerUpgrader {
        NIOWebSocketServerUpgrader(
            maxFrameSize: Self.maximumMessageBytes,
            shouldUpgrade: { channel, request in
                let allowed =
                    channel.remoteAddress?.ipAddress == guest && request.method == .GET
                    && Self.allowedPaths.contains(request.uri)
                return channel.eventLoop.makeSucceededFuture(allowed ? HTTPHeaders() : nil)
            },
            upgradePipelineHandler: { channel, _ in
                channel.pipeline.addHandler(
                    AppWebSocketBridge(
                        token: token, socket: socket,
                        coreVersion: coreVersion,
                        heartbeatInterval: heartbeatInterval))
            })
    }
}

private final class AppWebSocketBridge: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private enum Phase { case authenticating, rejecting, connecting, active, closed }
    private let token: [UInt8]
    private let socket: URL
    private let coreVersion: @Sendable () async -> String
    private let heartbeatInterval: TimeAmount
    private var phase = Phase.authenticating
    private var downstream: (any Channel)?
    private var upstream: (any Channel)?
    private var timeout: Scheduled<Void>?
    private var heartbeat: RepeatedTask?
    private var awaitingDownstreamPong = false
    private var awaitingUpstreamPong = false
    private var versionTask: Task<Void, Never>?
    private var fragment: ByteBuffer?
    private var coreFragment: (WebSocketOpcode, ByteBuffer)?

    init(
        token: String, socket: URL, coreVersion: @escaping @Sendable () async -> String,
        heartbeatInterval: TimeAmount
    ) {
        self.token = Array(token.utf8)
        self.socket = socket
        self.coreVersion = coreVersion
        self.heartbeatInterval = heartbeatInterval
    }

    func handlerAdded(context: ChannelHandlerContext) {
        downstream = context.channel
        let channel = context.channel
        timeout = context.eventLoop.scheduleTask(in: .seconds(10)) { channel.close(promise: nil) }
        let resolveVersion = coreVersion
        versionTask = Task { [weak self] in
            let version = await resolveVersion()
            channel.eventLoop.execute { [weak self] in
                guard let self, self.phase == .authenticating, channel.isActive else { return }
                let payload: [String: String] = ["type": "auth_required", "ha_version": version]
                guard let encoded = try? JSONSerialization.data(withJSONObject: payload),
                    let text = String(data: encoded, encoding: .utf8)
                else {
                    self.close()
                    return
                }
                self.send(text, to: channel, masked: false)
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.maskKey != nil else {
            close()
            return
        }
        switch frame.opcode {
        case .ping:
            sendFrame(frame.unmaskedData, opcode: .pong, to: context.channel, masked: false)
        case .pong:
            awaitingDownstreamPong = false
        case .connectionClose:
            close()
        case .text:
            guard fragment == nil else {
                close()
                return
            }
            if frame.fin { receive(frame.unmaskedData) } else { fragment = frame.unmaskedData }
        case .continuation:
            guard var buffered = fragment,
                buffered.readableBytes + frame.unmaskedData.readableBytes
                    <= SupervisorAppWebSocketConfiguration.maximumMessageBytes
            else {
                close()
                return
            }
            var data = frame.unmaskedData
            buffered.writeBuffer(&data)
            fragment = nil
            if frame.fin { receive(buffered) } else { fragment = buffered }
        default:
            close()
        }
    }

    private func receive(_ buffer: ByteBuffer) {
        guard let data = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes),
            let parsed = try? JSONSerialization.jsonObject(with: Data(data))
        else {
            close()
            return
        }
        switch phase {
        case .authenticating:
            guard let message = parsed as? [String: Any], message["type"] as? String == "auth",
                let supplied = (message["access_token"] as? String) ?? (message["api_password"] as? String),
                equal(Array(supplied.utf8), token)
            else {
                phase = .rejecting
                if let downstream {
                    send(#"{"type":"auth_invalid","message":"Invalid access"}"#, to: downstream, masked: false)
                        .whenComplete { [weak self] _ in self?.close() }
                } else {
                    close()
                }
                return
            }
            phase = .connecting
            connect()
        case .active:
            let commands: [Any] = (parsed as? [Any]) ?? [parsed]
            let allowed =
                !commands.isEmpty
                && commands.allSatisfy { command in
                    guard let command = command as? [String: Any],
                        let type = command["type"] as? String
                    else { return false }
                    return !type.hasPrefix("supervisor/") && !type.hasPrefix("hassio/")
                }
            if !allowed {
                guard let downstream else {
                    close()
                    return
                }
                let id = (parsed as? [String: Any])?["id"] ?? NSNull()
                let result: [String: Any] = [
                    "id": id, "type": "result", "success": false,
                    "error": ["code": "unauthorized", "message": "Unauthorized"],
                ]
                guard let encoded = try? JSONSerialization.data(withJSONObject: result),
                    let response = String(data: encoded, encoding: .utf8)
                else {
                    close()
                    return
                }
                send(response, to: downstream, masked: false)
                return
            }
            guard let upstream, upstream.isWritable else {
                close()
                return
            }
            // Core and Foundation resolve duplicate JSON keys differently.
            guard let canonical = try? JSONSerialization.data(withJSONObject: parsed) else {
                close()
                return
            }
            var normalized = upstream.allocator.buffer(capacity: canonical.count)
            normalized.writeBytes(canonical)
            sendFrame(normalized, opcode: .text, to: upstream, masked: true)
        case .rejecting:
            break
        case .connecting, .closed:
            close()
        }
    }

    private func connect() {
        guard let downstream else { return }
        let bridge = self
        let http = AppWebSocketHandshake(bridge: bridge)
        let upgrader = NIOWebSocketClientUpgrader(
            requestKey: NIOWebSocketClientUpgrader.randomRequestKey(),
            maxFrameSize: SupervisorAppWebSocketConfiguration.maximumMessageBytes,
            upgradePipelineHandler: { channel, _ in
                bridge.upstream = channel
                guard bridge.phase == .connecting else {
                    return channel.close()
                }
                return channel.pipeline.addHandler(CoreWebSocketBridge(bridge: bridge))
            }
        )
        let configuration: NIOHTTPClientUpgradeSendableConfiguration = (
            upgraders: [upgrader],
            completionHandler: { context in
                context.pipeline.removeHandler(http, promise: nil)
            }
        )
        ClientBootstrap(group: downstream.eventLoop).channelInitializer { channel in
            channel.pipeline.addHTTPClientHandlers(
                leftOverBytesStrategy: .forwardBytes, withClientUpgrade: configuration
            ).flatMap {
                channel.pipeline.addHandler(http)
            }
        }.connect(unixDomainSocketPath: socket.path).whenComplete { result in
            switch result {
            case .success(let channel):
                if bridge.phase == .closed { channel.close(promise: nil) } else { bridge.upstream = channel }
            case .failure:
                bridge.close()
            }
        }
    }

    fileprivate func receiveCore(_ frame: WebSocketFrame, channel: any Channel) {
        guard let downstream else {
            close()
            return
        }
        guard frame.maskKey == nil else {
            close()
            return
        }
        switch frame.opcode {
        case .ping:
            sendFrame(frame.unmaskedData, opcode: .pong, to: channel, masked: true)
        case .pong:
            awaitingUpstreamPong = false
        case .connectionClose:
            close()
        case .text, .binary:
            guard coreFragment == nil else {
                close()
                return
            }
            if frame.fin {
                receiveCoreMessage(frame.unmaskedData, opcode: frame.opcode, downstream: downstream)
            } else {
                coreFragment = (frame.opcode, frame.unmaskedData)
            }
        case .continuation:
            guard let (opcode, previous) = coreFragment,
                previous.readableBytes + frame.unmaskedData.readableBytes
                    <= SupervisorAppWebSocketConfiguration.maximumMessageBytes
            else {
                close()
                return
            }
            var buffered = previous
            var data = frame.unmaskedData
            buffered.writeBuffer(&data)
            coreFragment = nil
            if frame.fin {
                receiveCoreMessage(buffered, opcode: opcode, downstream: downstream)
            } else {
                coreFragment = (opcode, buffered)
            }
        default:
            close()
        }
    }

    private func receiveCoreMessage(_ data: ByteBuffer, opcode: WebSocketOpcode, downstream: any Channel) {
        guard downstream.isWritable else {
            close()
            return
        }
        if phase == .connecting {
            guard opcode == .text,
                let message = (try? JSONSerialization.jsonObject(with: Data(data.readableBytesView))) as? [String: Any],
                message["type"] as? String == "auth_ok"
            else {
                close()
                return
            }
            phase = .active
            timeout?.cancel()
            timeout = nil
            startHeartbeat(on: downstream.eventLoop)
        } else if phase != .active {
            close()
            return
        }
        sendFrame(data, opcode: opcode, to: downstream, masked: false)
    }

    private func startHeartbeat(on eventLoop: any EventLoop) {
        guard heartbeatInterval.nanoseconds > 0 else { return }
        heartbeat = eventLoop.scheduleRepeatedTask(initialDelay: heartbeatInterval, delay: heartbeatInterval) {
            [weak self] _ in
            guard let self, self.phase == .active, let downstream = self.downstream else { return }
            if self.awaitingDownstreamPong || self.awaitingUpstreamPong {
                self.close()
                return
            }
            self.awaitingDownstreamPong = true
            self.sendFrame(downstream.allocator.buffer(capacity: 0), opcode: .ping, to: downstream, masked: false)
            if let upstream = self.upstream {
                self.awaitingUpstreamPong = true
                self.sendFrame(upstream.allocator.buffer(capacity: 0), opcode: .ping, to: upstream, masked: true)
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        close()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { close() }

    fileprivate func close() {
        guard phase != .closed else { return }
        phase = .closed
        versionTask?.cancel()
        versionTask = nil
        timeout?.cancel()
        timeout = nil
        heartbeat?.cancel()
        heartbeat = nil
        downstream?.close(promise: nil)
        upstream?.close(promise: nil)
    }

    private func equal(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        a.count == b.count && zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    @discardableResult
    private func send(_ text: String, to channel: any Channel, masked: Bool) -> EventLoopFuture<Void> {
        var buffer = channel.allocator.buffer(capacity: text.utf8.count)
        buffer.writeString(text)
        return sendFrame(buffer, opcode: .text, to: channel, masked: masked)
    }

    @discardableResult
    private func sendFrame(
        _ data: ByteBuffer, opcode: WebSocketOpcode, to channel: any Channel,
        masked: Bool
    ) -> EventLoopFuture<Void> {
        let frame = WebSocketFrame(fin: true, opcode: opcode, maskKey: masked ? .random() : nil, data: data)
        let result = channel.writeAndFlush(frame)
        result.whenFailure { [weak self] _ in self?.close() }
        return result
    }
}

private final class AppWebSocketHandshake: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart
    private let bridge: AppWebSocketBridge

    init(bridge: AppWebSocketBridge) { self.bridge = bridge }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "localhost")
        context.write(
            wrapOutboundOut(
                .head(
                    .init(
                        version: .http1_1, method: .GET,
                        uri: "/api/websocket", headers: headers))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) { bridge.close() }
    func channelInactive(context: ChannelHandlerContext) {
        bridge.close()
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { bridge.close() }
}

private final class CoreWebSocketBridge: ChannelInboundHandler, Sendable {
    typealias InboundIn = WebSocketFrame
    private let bridge: AppWebSocketBridge

    init(bridge: AppWebSocketBridge) { self.bridge = bridge }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        bridge.receiveCore(unwrapInboundIn(data), channel: context.channel)
    }
    func channelInactive(context: ChannelHandlerContext) {
        bridge.close()
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { bridge.close() }
}
