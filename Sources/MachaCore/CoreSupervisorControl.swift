import CoreFoundation
import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

enum CoreSupervisorControlError: LocalizedError {
    case invalidRequest
    case unsupportedImage
    case invalidResponse
    case rejected
    case existingBackupSelection
    case timedOut
    case disconnected
    case cleanup(String)

    var errorDescription: String? {
        switch self {
        case .invalidRequest: "The Core Supervisor command is invalid."
        case .unsupportedImage: "The Home Assistant image is not supported for Supervisor commands."
        case .invalidResponse: "Core returned an invalid Supervisor response."
        case .rejected: "Core rejected the Supervisor command."
        case .existingBackupSelection: "Core's backup selection was already configured."
        case .timedOut: "The Core Supervisor command timed out."
        case .disconnected: "The Core Supervisor connection closed unexpectedly."
        case .cleanup(let message): "The Core Supervisor connection could not be cleaned up: \(message)"
        }
    }
}

enum CoreSupervisorControl {
    static func run(
        socket: URL, request: Data,
        timeoutSeconds: Int64 = 90
    ) async throws -> Data {
        let command = try CoreControlCommand(request: request)
        guard timeoutSeconds > 0 else { throw CoreSupervisorControlError.invalidRequest }
        try Task.checkCancellation()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let operation = CoreControlOperation(
            loop: group.next(), socket: socket, command: command,
            timeoutSeconds: min(timeoutSeconds, command.startup ? 180 : 60)
        )
        let result: Result<Data, any Error>
        do {
            let value = try await withTaskCancellationHandler {
                try await operation.start().get()
            } onCancel: {
                operation.cancel()
            }
            try Task.checkCancellation()
            result = .success(value)
        } catch {
            result = .failure(error)
        }
        do {
            try await Task.detached { try await group.shutdownGracefully() }.value
        } catch {
            if case .failure(let original) = result {
                throw CoreSupervisorControlError.cleanup(
                    "\(original.localizedDescription); \(error.localizedDescription)"
                )
            }
            throw CoreSupervisorControlError.cleanup(error.localizedDescription)
        }
        return try result.get()
    }
}

private enum CoreControlCommand: Sendable {
    case initializeBackup
    case waitRunning
    case backupStart
    case backupEnd
    case event(Data)
    case ingressUser(String)
    case authList

    var startup: Bool {
        switch self {
        case .initializeBackup, .waitRunning: true
        default: false
        }
    }

    init(request: Data) throws {
        guard request.count <= 64 * 1024,
            let value = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
            let operation = value["operation"] as? String
        else {
            throw CoreSupervisorControlError.invalidRequest
        }
        switch operation {
        case "initialize_backup" where Set(value.keys) == ["operation"]:
            self = .initializeBackup
        case "wait_running" where Set(value.keys) == ["operation"]:
            self = .waitRunning
        case "start" where Set(value.keys) == ["operation"]:
            self = .backupStart
        case "end" where Set(value.keys) == ["operation"]:
            self = .backupEnd
        case "event" where Set(value.keys) == ["operation", "data"]:
            guard let data = value["data"] as? [String: Any] else {
                throw CoreSupervisorControlError.invalidRequest
            }
            self = .event(try JSONSerialization.data(withJSONObject: data))
        case "ingress_user" where Set(value.keys) == ["operation", "user_id"]:
            guard let id = value["user_id"] as? String,
                !id.isEmpty, id.unicodeScalars.count <= 128
            else {
                throw CoreSupervisorControlError.invalidRequest
            }
            self = .ingressUser(id)
        case "auth_list" where Set(value.keys) == ["operation"]:
            self = .authList
        default:
            throw CoreSupervisorControlError.invalidRequest
        }
    }
}

private final class CoreControlOperation: @unchecked Sendable {
    private enum Phase {
        case greeting, config, agents, selection, update, verification, single
    }

    private let loop: any EventLoop
    private let socket: URL
    private let command: CoreControlCommand
    private let timeoutSeconds: Int64
    private let promise: EventLoopPromise<Data>
    private var timeout: Scheduled<Void>?
    private var retry: Scheduled<Void>?
    private var channel: (any Channel)?
    private var finished = false
    private var phase = Phase.greeting
    private var commandID = 0
    private var fragment: ByteBuffer?
    private let maximumMessageBytes = 4 * 1024 * 1024

    init(loop: any EventLoop, socket: URL, command: CoreControlCommand, timeoutSeconds: Int64) {
        self.loop = loop
        self.socket = socket
        self.command = command
        self.timeoutSeconds = timeoutSeconds
        promise = loop.makePromise(of: Data.self)
    }

    func start() -> EventLoopFuture<Data> {
        loop.execute {
            guard !self.finished else { return }
            self.timeout = self.loop.scheduleTask(in: .seconds(self.timeoutSeconds)) {
                self.finish(.failure(CoreSupervisorControlError.timedOut))
            }
            self.connect()
        }
        return promise.futureResult
    }

    func cancel() {
        loop.execute { self.finish(.failure(CancellationError())) }
    }

    fileprivate func connected(_ channel: any Channel) {
        if finished { channel.close(promise: nil) } else { self.channel = channel }
    }

    fileprivate func disconnected(_ channel: any Channel) {
        guard !finished else { return }
        if let current = self.channel, current !== channel { return }
        self.channel = nil
        if command.startup && phase == .greeting {
            scheduleReconnect()
        } else {
            finish(.failure(CoreSupervisorControlError.disconnected))
        }
    }

    fileprivate func channelError(_ error: any Error, channel: any Channel) {
        let transientIO: Bool
        if let io = error as? IOError {
            transientIO = [ECONNRESET, ECONNABORTED, EPIPE, ENOTCONN].contains(io.errnoCode)
        } else if let channelError = error as? ChannelError {
            transientIO = [.ioOnClosedChannel, .inputClosed, .outputClosed].contains(channelError)
        } else {
            transientIO = false
        }
        if command.startup && phase == .greeting && transientIO {
            channel.close(promise: nil)
        } else {
            finish(.failure(error))
        }
    }

    private func scheduleReconnect() {
        guard !finished else { return }
        retry?.cancel()
        retry = loop.scheduleTask(in: .seconds(1)) { self.connect() }
    }

    private func connect() {
        guard !finished else { return }
        let handshake = CoreControlHandshake(operation: self)
        let upgrader = NIOWebSocketClientUpgrader(
            requestKey: NIOWebSocketClientUpgrader.randomRequestKey(),
            maxFrameSize: maximumMessageBytes,
            upgradePipelineHandler: { channel, _ in
                channel.pipeline.addHandler(CoreControlFrames(operation: self))
            }
        )
        let upgrade: NIOHTTPClientUpgradeSendableConfiguration = (
            upgraders: [upgrader],
            completionHandler: { context in
                context.pipeline.removeHandler(handshake, promise: nil)
            }
        )
        ClientBootstrap(group: loop).channelInitializer { channel in
            channel.pipeline.addHTTPClientHandlers(
                leftOverBytesStrategy: .forwardBytes, withClientUpgrade: upgrade
            ).flatMap {
                channel.pipeline.addHandler(handshake)
            }
        }.connect(unixDomainSocketPath: socket.path).whenComplete { result in
            switch result {
            case .success(let channel):
                if self.finished { channel.close(promise: nil) }
            case .failure(let error):
                if self.command.startup, let io = error as? IOError,
                    io.errnoCode == ENOENT || io.errnoCode == ECONNREFUSED
                {
                    self.scheduleReconnect()
                } else {
                    self.finish(.failure(error))
                }
            }
        }
    }

    fileprivate func receive(_ frame: WebSocketFrame, channel: any Channel) {
        guard !finished else { return }
        guard frame.maskKey == nil else {
            finish(.failure(CoreSupervisorControlError.invalidResponse))
            return
        }
        switch frame.opcode {
        case .ping:
            sendFrame(frame.unmaskedData, opcode: .pong, channel: channel)
        case .pong:
            break
        case .connectionClose:
            finish(.failure(CoreSupervisorControlError.disconnected))
        case .text:
            guard fragment == nil, frame.unmaskedData.readableBytes <= maximumMessageBytes else {
                finish(.failure(CoreSupervisorControlError.invalidResponse))
                return
            }
            if frame.fin { receiveMessage(frame.unmaskedData, channel: channel) } else { fragment = frame.unmaskedData }
        case .continuation:
            guard var buffered = fragment,
                buffered.readableBytes + frame.unmaskedData.readableBytes <= maximumMessageBytes
            else {
                finish(.failure(CoreSupervisorControlError.invalidResponse))
                return
            }
            var data = frame.unmaskedData
            buffered.writeBuffer(&data)
            fragment = nil
            if frame.fin { receiveMessage(buffered, channel: channel) } else { fragment = buffered }
        default:
            finish(.failure(CoreSupervisorControlError.invalidResponse))
        }
    }

    private func receiveMessage(_ buffer: ByteBuffer, channel: any Channel) {
        do {
            guard let message = try JSONSerialization.jsonObject(with: Data(buffer.readableBytesView)) as? [String: Any]
            else {
                throw CoreSupervisorControlError.invalidResponse
            }
            if phase == .greeting {
                guard message["type"] as? String == "auth_ok" else { throw CoreSupervisorControlError.rejected }
                if let version = message["ha_version"] as? String,
                    !CoreVersion.isSupported(version)
                {
                    throw CoreSupervisorControlError.unsupportedImage
                }
                switch command {
                case .initializeBackup, .waitRunning:
                    phase = .config
                    try sendCommand("get_config", channel: channel)
                case .backupStart:
                    phase = .single
                    try sendCommand("backup/start", channel: channel)
                case .backupEnd:
                    phase = .single
                    try sendCommand("backup/end", channel: channel)
                case .event(let data):
                    phase = .single
                    let value = try JSONSerialization.jsonObject(with: data)
                    try sendCommand("supervisor/event", values: ["data": value], channel: channel)
                case .ingressUser, .authList:
                    phase = .single
                    try sendCommand("config/auth/list", channel: channel)
                }
                return
            }
            guard message["id"] as? Int == commandID,
                let success = message["success"] as? NSNumber,
                CFGetTypeID(success) == CFBooleanGetTypeID()
            else {
                throw CoreSupervisorControlError.invalidResponse
            }
            guard success.boolValue else { throw CoreSupervisorControlError.rejected }
            let result = message["result"]
            switch phase {
            case .config:
                guard let config = result as? [String: Any], let state = config["state"] as? String else {
                    throw CoreSupervisorControlError.invalidResponse
                }
                if state != "RUNNING" {
                    retry = loop.scheduleTask(in: .seconds(1)) {
                        do { try self.sendCommand("get_config", channel: channel) } catch {
                            self.finish(.failure(error))
                        }
                    }
                } else if case .waitRunning = command {
                    try succeed()
                } else {
                    phase = .agents
                    try sendCommand("backup/agents/info", channel: channel)
                }
            case .agents:
                guard let data = result as? [String: Any], let agents = data["agents"] as? [[String: Any]] else {
                    throw CoreSupervisorControlError.invalidResponse
                }
                if agents.contains(where: { $0["agent_id"] as? String == "hassio.local" }) {
                    phase = .selection
                    try sendCommand("backup/config/info", channel: channel)
                } else {
                    retry = loop.scheduleTask(in: .seconds(1)) {
                        do { try self.sendCommand("backup/agents/info", channel: channel) } catch {
                            self.finish(.failure(error))
                        }
                    }
                }
            case .selection, .verification:
                guard let data = result as? [String: Any], let config = data["config"] as? [String: Any],
                    let create = config["create_backup"] as? [String: Any],
                    let selected = create["agent_ids"] as? [String]
                else {
                    throw CoreSupervisorControlError.invalidResponse
                }
                if selected == ["hassio.local"] {
                    try succeed()
                } else if phase == .selection && selected.isEmpty {
                    phase = .update
                    try sendCommand(
                        "backup/config/update",
                        values: [
                            "create_backup": ["agent_ids": ["hassio.local"]]
                        ], channel: channel)
                } else if phase == .selection {
                    throw CoreSupervisorControlError.existingBackupSelection
                } else {
                    throw CoreSupervisorControlError.invalidResponse
                }
            case .update:
                phase = .verification
                try sendCommand("backup/config/info", channel: channel)
            case .single:
                if case .ingressUser(let id) = command {
                    guard let users = result as? [[String: Any]] else {
                        throw CoreSupervisorControlError.invalidResponse
                    }
                    let user = users.first { $0["id"] as? String == id }
                    let selected: Any
                    if let user {
                        selected = Dictionary(
                            uniqueKeysWithValues: ["id", "name", "username", "group_ids", "is_active"].map {
                                ($0, user[$0] ?? NSNull())
                            })
                    } else {
                        selected = NSNull()
                    }
                    try finishJSON(["user": selected])
                } else if case .authList = command {
                    guard let users = result as? [[String: Any]] else {
                        throw CoreSupervisorControlError.invalidResponse
                    }
                    let mapped: [[String: Any]] = users.compactMap { user in
                        guard let username = user["username"] as? String, !username.isEmpty else { return nil }
                        let groupIDs = (user["group_ids"] as? [Any])?.compactMap { $0 as? String } ?? []
                        return [
                            "username": username,
                            "name": user["name"] as? String ?? NSNull(),
                            "is_owner": user["is_owner"] as? Bool ?? false,
                            "is_active": user["is_active"] as? Bool ?? false,
                            "local_only": user["local_only"] as? Bool ?? false,
                            "group_ids": groupIDs,
                        ]
                    }
                    try finishJSON(["users": mapped])
                } else {
                    try succeed()
                }
            case .greeting:
                throw CoreSupervisorControlError.invalidResponse
            }
        } catch {
            finish(.failure(error))
        }
    }

    private func sendCommand(_ type: String, values: [String: Any] = [:], channel: any Channel) throws {
        guard !finished else { return }
        commandID += 1
        var object = values
        object["id"] = commandID
        object["type"] = type
        let data = try JSONSerialization.data(withJSONObject: object)
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        sendFrame(buffer, opcode: .text, channel: channel)
    }

    private func sendFrame(_ data: ByteBuffer, opcode: WebSocketOpcode, channel: any Channel) {
        let frame = WebSocketFrame(fin: true, opcode: opcode, maskKey: .random(), data: data)
        channel.writeAndFlush(frame).whenFailure { self.finish(.failure($0)) }
    }

    private func succeed() throws {
        try finishJSON(["ok": true])
    }

    private func finishJSON(_ value: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: value)
        guard data.count <= 64 * 1024 else { throw ArchiveHelper.Error.validationOutputTooLarge }
        finish(.success(data))
    }

    fileprivate func fail(_ error: any Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<Data, any Error>) {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        retry?.cancel()
        guard let channel else {
            promise.completeWith(result)
            return
        }
        channel.close().whenComplete { closeResult in
            switch closeResult {
            case .success:
                self.promise.completeWith(result)
            case .failure(let error as ChannelError) where error == .alreadyClosed:
                self.promise.completeWith(result)
            case .failure(let error):
                if case .failure(let original) = result {
                    self.promise.fail(
                        CoreSupervisorControlError.cleanup(
                            "\(original.localizedDescription); \(error.localizedDescription)"
                        ))
                } else {
                    self.promise.fail(CoreSupervisorControlError.cleanup(error.localizedDescription))
                }
            }
        }
    }
}

private final class CoreControlHandshake: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart
    private let operation: CoreControlOperation

    init(operation: CoreControlOperation) { self.operation = operation }

    func channelActive(context: ChannelHandlerContext) {
        operation.connected(context.channel)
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

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        operation.fail(CoreSupervisorControlError.invalidResponse)
    }

    func channelInactive(context: ChannelHandlerContext) {
        operation.disconnected(context.channel)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        operation.channelError(error, channel: context.channel)
    }
}

private final class CoreControlFrames: ChannelInboundHandler, Sendable {
    typealias InboundIn = WebSocketFrame
    private let operation: CoreControlOperation

    init(operation: CoreControlOperation) { self.operation = operation }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        operation.receive(unwrapInboundIn(data), channel: context.channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        operation.disconnected(context.channel)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        operation.channelError(error, channel: context.channel)
    }
}
