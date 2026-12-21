import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

struct SupervisorHTTPRequest: Sendable {
    let method: String
    let target: String
    let range: String?
    let body: Data
    let upload: SupervisorUploadFile?
    let contentType: String?
    let accept: String?
    let upgrade: String?
    let forwardHeaders: [String: String]

    init(method: String, target: String, range: String?, body: Data,
         upload: SupervisorUploadFile? = nil, contentType: String? = nil, accept: String? = nil,
         upgrade: String? = nil, forwardHeaders: [String: String] = [:]) {
        self.method = method
        self.target = target
        self.range = range
        self.body = body
        self.upload = upload
        self.contentType = contentType
        self.accept = accept
        self.upgrade = upgrade
        self.forwardHeaders = forwardHeaders
    }
}

struct SupervisorHTTPResponse: Sendable {
    enum Body: Sendable {
        case data(Data)
        case stream(AsyncThrowingStream<Data, Error>)
    }

    let status: Int
    let contentType: String?
    let body: Body
    let headers: [String: String]

    init(status: Int, contentType: String?, body: Data, headers: [String: String] = [:]) {
        self.status = status
        self.contentType = contentType
        self.body = .data(body)
        self.headers = headers
    }

    init(status: Int, contentType: String?, stream: AsyncThrowingStream<Data, Error>,
         headers: [String: String] = [:]) {
        self.status = status
        self.contentType = contentType
        self.body = .stream(stream)
        self.headers = headers
    }

    static func error(_ status: Int, _ message: String) -> Self {
        do {
            let body = try JSONSerialization.data(withJSONObject: ["result": "error", "message": message])
            return Self(status: status, contentType: "application/json", body: body)
        } catch {
            UnifiedLogging.supervisor.error("unable to encode Supervisor error response")
            return Self(status: 500, contentType: "application/json",
                        body: Data(#"{"result":"error","message":"Internal error"}"#.utf8))
        }
    }
}

enum SupervisorHTTPTransportError: Error {
    case invalidAddress
    case invalidToken
    case invalidSocketDirectory
}

private enum SupervisorHTTPPeer: Sendable {
    case guest(address: String?, token: [UInt8], authorization: [UInt8])
    case privateSocket
}

actor SupervisorHTTPTransport {
    typealias Handler = @Sendable (SupervisorHTTPRequest) async -> SupervisorHTTPResponse
    struct UploadConfiguration: Sendable {
        let directory: URL
        let maximumArchiveBytes: Int64
    }
    private let group: MultiThreadedEventLoopGroup
    private let listener: any Channel
    private let connections: SupervisorHTTPConnections
    private let uploadPool: NIOThreadPool?

    private init(group: MultiThreadedEventLoopGroup, listener: any Channel,
                 connections: SupervisorHTTPConnections, uploadPool: NIOThreadPool?) {
        self.group = group
        self.listener = listener
        self.connections = connections
        self.uploadPool = uploadPool
    }

    static func start(host: String, port: Int, guest: String, token: String,
                      uploads: UploadConfiguration? = nil,
                      webSocket: SupervisorAppWebSocketConfiguration? = nil,
                      handler: @escaping Handler) async throws -> SupervisorHTTPTransport {
        var hostAddress = in_addr()
        var guestAddress = in_addr()
        guard inet_pton(AF_INET, host, &hostAddress) == 1, hostAddress.s_addr != 0,
              inet_pton(AF_INET, guest, &guestAddress) == 1, guestAddress.s_addr != 0,
              (0...65535).contains(port) else {
            throw SupervisorHTTPTransportError.invalidAddress
        }
        guard token.utf8.count >= 32, token.utf8.count <= 256,
              token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw SupervisorHTTPTransportError.invalidToken
        }
        return try await start(peer: .guest(address: guest, token: Array(token.utf8),
                                            authorization: Array(("Bearer " + token).utf8)),
                               host: host, port: port, socket: nil, uploads: uploads, webSocket: webSocket,
                               ingress: nil, handler: handler)
    }

    static func startGuestSocket(path: URL, token: String,
                                 uploads: UploadConfiguration? = nil,
                                 webSocket: SupervisorAppWebSocketConfiguration? = nil,
                                 handler: @escaping Handler) async throws -> SupervisorHTTPTransport {
        guard path.isFileURL, path.path.hasPrefix("/"),
              path.path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw SupervisorHTTPTransportError.invalidAddress
        }
        guard token.utf8.count >= 32, token.utf8.count <= 256,
              token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw SupervisorHTTPTransportError.invalidToken
        }
        let directory = path.deletingLastPathComponent()
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SupervisorHTTPTransportError.invalidSocketDirectory }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw SupervisorHTTPTransportError.invalidSocketDirectory
        }
        var existing = stat()
        guard fstatat(fd, path.lastPathComponent, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw SupervisorHTTPTransportError.invalidSocketDirectory
        }
        return try await start(peer: .guest(address: nil, token: Array(token.utf8),
                                            authorization: Array(("Bearer " + token).utf8)),
                               host: nil, port: nil, socket: path.path,
                               uploads: uploads, webSocket: webSocket, ingress: nil, handler: handler)
    }

    // The directory must be a private, user-owned direct child of the system
    // temporary directory. Core authenticates this socket by possession.
    static func startPrivateSocket(directory: URL, uploads: UploadConfiguration? = nil,
                                   ingress: SupervisorIngress? = nil,
                                   handler: @escaping Handler) async throws -> SupervisorHTTPTransport {
        guard directory.isFileURL, directory.path.hasPrefix("/") else {
            throw SupervisorHTTPTransportError.invalidSocketDirectory
        }
        let parent = directory.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let temporary = URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath()
        guard parent == temporary else { throw SupervisorHTTPTransportError.invalidSocketDirectory }
        var parentInfo = stat()
        guard stat(temporary.path, &parentInfo) == 0, parentInfo.st_uid == 0,
              parentInfo.st_mode & S_IFMT == S_IFDIR, parentInfo.st_mode & S_ISVTX != 0 else {
            throw SupervisorHTTPTransportError.invalidSocketDirectory
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SupervisorHTTPTransportError.invalidSocketDirectory }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw SupervisorHTTPTransportError.invalidSocketDirectory
        }
        let socket = directory.appendingPathComponent("supervisor.sock").path
        guard socket.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw SupervisorHTTPTransportError.invalidAddress
        }
        var existing = stat()
        guard fstatat(fd, "supervisor.sock", &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw SupervisorHTTPTransportError.invalidSocketDirectory
        }
        return try await start(peer: .privateSocket, host: nil, port: nil, socket: socket,
                               uploads: uploads, webSocket: nil, ingress: ingress, handler: handler)
    }

    private static func start(peer: SupervisorHTTPPeer, host: String?, port: Int?, socket: String?,
                              uploads: UploadConfiguration?, webSocket: SupervisorAppWebSocketConfiguration?,
                              ingress: SupervisorIngress?,
                              handler: @escaping Handler) async throws -> SupervisorHTTPTransport {
        let ingressWebSocket = ingress.map(SupervisorIngressWebSocketConfiguration.init)
        let uploadDirectory: SupervisorUploadDirectory?
        if let uploads {
            guard uploads.maximumArchiveBytes > 0, uploads.maximumArchiveBytes <= Int64.max - 16384 else {
                throw SupervisorHTTPTransportError.invalidAddress
            }
            uploadDirectory = try SupervisorUploadDirectory(directory: uploads.directory)
        } else {
            uploadDirectory = nil
        }
        let uploadPool = uploads.map { _ in NIOThreadPool(numberOfThreads: 1) }
        uploadPool?.start()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let connections = SupervisorHTTPConnections()
        do {
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 32)
                .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
                .childChannelOption(ChannelOptions.recvAllocator,
                                    value: FixedSizeRecvByteBufferAllocator(capacity: 64 * 1024))
                .childChannelInitializer { channel in
                    var limits = NIOHTTPDecoderLimitConfiguration()
                    limits.maxHeaderFieldSize = 8192
                    limits.maxHeaderListSize = 16384
                    limits.maxHeaderFieldCount = 64
                    let connection = SupervisorHTTPConnection(peer: peer, handler: handler,
                                                              connections: connections, uploads: uploads,
                                                              uploadDirectory: uploadDirectory, uploadPool: uploadPool,
                                                              ingress: ingress)
                    let upgrader = webSocket?.upgrader() ?? ingressWebSocket?.upgrader()
                    let upgrade: NIOHTTPServerUpgradeSendableConfiguration? = upgrader.map {
                        (upgraders: [$0], completionHandler: { context in
                            context.pipeline.removeHandler(connection, promise: nil)
                        })
                    }
                    return channel.pipeline.configureHTTPServerPipeline(
                        withServerUpgrade: upgrade,
                        withDecoderLimitConfiguration: limits
                    ).flatMapThrowing {
                        try channel.pipeline.syncOperations.addHandlers([
                            IdleStateHandler(readTimeout: .seconds(30)),
                            connection
                        ])
                    }
                }
            let listener: any Channel
            if let socket {
                listener = try await bootstrap.bind(unixDomainSocketPath: socket).get()
                if chmod(socket, 0o600) != 0 {
                    let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    try await listener.close().get()
                    throw error
                }
            } else if let host, let port {
                listener = try await bootstrap.bind(host: host, port: port).get()
            } else {
                throw SupervisorHTTPTransportError.invalidAddress
            }
            return SupervisorHTTPTransport(group: group, listener: listener, connections: connections,
                                           uploadPool: uploadPool)
        } catch {
            do {
                try await uploadPool?.shutdownGracefully()
            } catch {
                UnifiedLogging.supervisor.error("unable to shut down Supervisor upload worker after startup failure")
            }
            do {
                try await group.shutdownGracefully()
            } catch {
                UnifiedLogging.supervisor.error("unable to shut down Supervisor event loop after startup failure")
            }
            throw error
        }
    }

    var port: Int? { listener.localAddress?.port }

    func stop() async throws {
        var failure: Error?
        do {
            try await listener.close().get()
        } catch ChannelError.alreadyClosed {
        } catch {
            failure = error
        }
        for channel in connections.snapshot() {
            do {
                try await channel.close().get()
            } catch ChannelError.alreadyClosed {
            } catch {
                if failure == nil { failure = error }
            }
        }
        do {
            try await uploadPool?.shutdownGracefully()
        } catch {
            if failure == nil { failure = error }
        }
        do {
            try await group.shutdownGracefully()
        } catch {
            if failure == nil { failure = error }
        }
        if let failure { throw failure }
    }
}

private final class SupervisorHTTPConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [ObjectIdentifier: any Channel] = [:]

    func add(_ channel: any Channel) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard channels.count < 16 else { return false }
        channels[ObjectIdentifier(channel)] = channel
        return true
    }

    func remove(_ channel: any Channel) {
        lock.lock()
        defer { lock.unlock() }
        channels.removeValue(forKey: ObjectIdentifier(channel))
    }

    func snapshot() -> [any Channel] {
        lock.lock()
        defer { lock.unlock() }
        return Array(channels.values)
    }
}

// Mutable connection state is accessed only on its channel's event loop.
private final class SupervisorHTTPConnection: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    private struct Upload {
        var decoder: SupervisorMultipartDecoder
        let file: SupervisorUploadFile
        var pending: [Data] = []
        var buffered = 0
        var writing = false
        var ended = false
        var sealing = false
    }

    private let peer: SupervisorHTTPPeer
    private let handler: SupervisorHTTPTransport.Handler
    private let connections: SupervisorHTTPConnections
    private let uploads: SupervisorHTTPTransport.UploadConfiguration?
    private let uploadDirectory: SupervisorUploadDirectory?
    private let uploadPool: NIOThreadPool?
    private let ingress: SupervisorIngress?
    private var request: HTTPRequestHead?
    private var body = Data()
    private var finished = false
    private var inputEnded = false
    private var rejecting = false
    private var responseFinished = false
    private var discardedBytes = 0
    private var drainDeadline: Scheduled<Void>?
    private var task: Task<Void, Never>?
    private var upload: Upload?
    private var ingressAuthorizing = false
    private var ingressPending: [HTTPServerRequestPart] = []
    private var ingressPendingBytes = 0
    private var ingressStream: SupervisorIngressUpload?
    private let maximumBodySize = 64 * 1024
    private var bodyLimit = 64 * 1024

    init(peer: SupervisorHTTPPeer, handler: @escaping SupervisorHTTPTransport.Handler,
         connections: SupervisorHTTPConnections, uploads: SupervisorHTTPTransport.UploadConfiguration?,
         uploadDirectory: SupervisorUploadDirectory?, uploadPool: NIOThreadPool?, ingress: SupervisorIngress?) {
        self.peer = peer
        self.handler = handler
        self.connections = connections
        self.uploads = uploads
        self.uploadDirectory = uploadDirectory
        self.uploadPool = uploadPool
        self.ingress = ingress
    }

    func channelActive(context: ChannelHandlerContext) {
        if case .guest(let address?, _, _) = peer, context.remoteAddress?.ipAddress != address {
            context.close(promise: nil)
            return
        }
        guard connections.add(context.channel) else {
            context.close(promise: nil)
            return
        }
        let channel = context.channel
        let connections = self.connections
        channel.closeFuture.whenComplete { _ in connections.remove(channel) }
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        task?.cancel()
        drainDeadline?.cancel()
        drainDeadline = nil
        upload = nil
        ingressStream?.cancel()
        ingressStream = nil
        ingressPending.removeAll()
        connections.remove(context.channel)
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        if finished {
            if rejecting {
                switch part {
                case .body(let buffer):
                    discardedBytes += buffer.readableBytes
                    if discardedBytes > 1024 * 1024 { context.close(promise: nil) }
                case .end:
                    inputEnded = true
                    if responseFinished { context.close(promise: nil) }
                case .head:
                    context.close(promise: nil)
                }
            }
            return
        }
        switch part {
        case .head(let head):
            guard request == nil else {
                respond(context.channel, .error(400, "Invalid request"))
                return
            }
            if case .guest(_, let token, let authorization) = peer {
                guard authenticateGuest(head.headers, token: token, authorization: authorization) else {
                    respond(context.channel, .error(401, "Unauthorized"))
                    return
                }
            }
            guard head.uri.utf8.count <= 4096 else {
                respond(context.channel, .error(414, "Request target too long"))
                return
            }
            let uploadRequest = head.method == .POST
                && URLComponents(string: head.uri)?.path == "/backups/new/upload"
            let ingressRequest: Bool
            if case .privateSocket = peer {
                ingressRequest = head.uri.hasPrefix("/ingress/") &&
                    !["/ingress/session", "/ingress/validate_session", "/ingress/panels"].contains(head.uri)
            } else {
                ingressRequest = false
            }
            bodyLimit = ingressRequest ? 16 * 1024 * 1024 : maximumBodySize
            let streamCandidate = ingressRequest && head.method == .POST && ingress != nil
                && !["/ingress/session", "/ingress/validate_session", "/ingress/panels"]
                    .contains(URLComponents(string: head.uri)?.path ?? "")
            let maximum = uploadRequest ? (uploads?.maximumArchiveBytes ?? 0) + 16384
                : (streamCandidate ? Int64.max : Int64(bodyLimit))
            let lengths = head.headers["content-length"]
            guard lengths.count <= 1,
                  lengths.first.map({ Int64($0).map { $0 >= 0 && $0 <= maximum } ?? false }) ?? true else {
                respond(context.channel, .error(413, "Request body too large"))
                return
            }
            guard head.headers["expect"].isEmpty else {
                respond(context.channel, .error(417, "Expectation unsupported"))
                return
            }
            guard head.headers["range"].count <= 1 else {
                respond(context.channel, .error(400, "Invalid range"))
                return
            }
            guard head.headers["content-type"].count <= 1, head.headers["accept"].count <= 1,
                  head.headers["upgrade"].count <= 1 else {
                respond(context.channel, .error(400, "Invalid request headers"))
                return
            }
            if uploadRequest {
                guard let uploads, let uploadDirectory, uploadPool != nil else {
                    respond(context.channel, .error(503, "Backup uploads are unavailable"))
                    return
                }
                guard head.headers["content-type"].count == 1, head.headers["range"].isEmpty else {
                    respond(context.channel, .error(400, "Invalid upload headers"))
                    return
                }
                do {
                    let boundary = try SupervisorMultipartDecoder.boundary(from: head.headers["content-type"][0])
                    let decoder = try SupervisorMultipartDecoder(boundary: boundary,
                                                                 maximumArchiveBytes: uploads.maximumArchiveBytes)
                    upload = Upload(decoder: decoder, file: try uploadDirectory.create())
                } catch is SupervisorMultipartError {
                    respond(context.channel, .error(400, "Invalid multipart upload"))
                    return
                } catch {
                    UnifiedLogging.supervisor.error("unable to stage Supervisor upload")
                    respond(context.channel, .error(500, "Unable to stage backup upload"))
                    return
                }
                request = head
                let channel = context.channel
                channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { result in
                    switch result {
                    case .success: channel.read()
                    case .failure: channel.close(promise: nil)
                    }
                }
                return
            }
            request = head
            if streamCandidate, let ingress {
                ingressAuthorizing = true
                let channel = context.channel
                channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in
                    channel.close(promise: nil)
                }
                let message = makeRequest(head, body: Data())
                task = Task { [weak self] in
                    do {
                        let destination = try await ingress.authorize(message)
                        channel.eventLoop.execute { [weak self] in
                            self?.authorizedIngress(destination, message: message, channel: channel)
                        }
                    } catch {
                        let response = SupervisorIngress.authorizationError(error)
                        channel.eventLoop.execute { [weak self] in
                            guard let self, channel.isActive, self.ingressAuthorizing else { return }
                            self.respond(channel, response)
                        }
                    }
                }
            }
        case .body(var buffer):
            if ingressAuthorizing {
                ingressPendingBytes += buffer.readableBytes
                guard ingressPendingBytes <= 256 * 1024 else {
                    respond(context.channel, .error(413, "Ingress buffering limit exceeded"))
                    return
                }
                ingressPending.append(.body(buffer))
                return
            }
            if let ingressStream {
                ingressStream.receive(buffer)
                return
            }
            if upload != nil {
                guard let data = buffer.readBytes(length: buffer.readableBytes) else {
                    respond(context.channel, .error(400, "Invalid upload"))
                    return
                }
                receiveUpload(Data(data), channel: context.channel)
                return
            }
            guard request != nil, buffer.readableBytes <= bodyLimit - body.count else {
                respond(context.channel, .error(413, "Request body too large"))
                return
            }
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                body.append(contentsOf: bytes)
            }
        case .end:
            inputEnded = true
            if ingressAuthorizing {
                ingressPending.append(.end(nil))
                return
            }
            if let ingressStream {
                ingressStream.finishInput()
                return
            }
            guard let request else {
                respond(context.channel, .error(400, "Invalid request"))
                return
            }
            if upload != nil {
                finishUpload(channel: context.channel)
                return
            }
            finishRequest(request, channel: context.channel)
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        ingressStream?.readComplete()
        context.fireChannelReadComplete()
    }

    private static let excludedRequestHeaders: Set<String> = [
        "host", "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
        "te", "trailers", "transfer-encoding", "upgrade", "content-length",
        "content-type", "accept", "range", "x-supervisor-token", "x-hassio-key"
    ]

    private func makeRequest(_ request: HTTPRequestHead, body: Data) -> SupervisorHTTPRequest {
        var connectionTokens = Set<String>()
        for value in request.headers["connection"] {
            for token in value.split(separator: ",") {
                let normalized = token.trimmingCharacters(in: .whitespaces).lowercased()
                if !normalized.isEmpty { connectionTokens.insert(normalized) }
            }
        }
        var forwarded: [String: String] = [:]
        for (rawName, value) in request.headers {
            let name = rawName.lowercased()
            guard !Self.excludedRequestHeaders.contains(name), !connectionTokens.contains(name) else { continue }
            if let existing = forwarded[name] {
                forwarded[name] = name == "cookie" ? "\(existing); \(value)" : "\(existing), \(value)"
            } else {
                forwarded[name] = value
            }
        }
        return SupervisorHTTPRequest(method: request.method.rawValue, target: request.uri,
                                     range: request.headers["range"].first, body: body,
                                     contentType: request.headers["content-type"].first,
                                     accept: request.headers["accept"].first,
                                     upgrade: request.headers["upgrade"].first,
                                     forwardHeaders: forwarded)
    }

    private func finishRequest(_ request: HTTPRequestHead, channel: any Channel) {
        finished = true
        let message = makeRequest(request, body: body)
        let handler = self.handler
        task = Task {
            let response = await handler(message)
            await Self.write(response, to: channel)
        }
    }

    private func authorizedIngress(_ destination: SupervisorIngress.Destination,
                                   message: SupervisorHTTPRequest, channel: any Channel) {
        guard channel.isActive, ingressAuthorizing, !finished, let request else { return }
        ingressAuthorizing = false
        let pending = ingressPending
        ingressPending.removeAll()
        ingressPendingBytes = 0
        if destination.stream {
            guard message.upgrade == nil else {
                respond(channel, .error(501, "Ingress WebSocket is unavailable"))
                return
            }
            let stream = SupervisorIngressUpload(downstream: channel, request: message,
                                                 contentLength: request.headers["content-length"].first,
                                                 destination: destination) { [weak self] response in
                guard let self, channel.isActive, !self.finished else { return }
                self.respond(channel, response)
            }
            ingressStream = stream
            for part in pending {
                switch part {
                case .body(let buffer): stream.receive(buffer)
                case .end: stream.finishInput()
                case .head: break
                }
            }
            stream.connect()
        } else {
            if let length = request.headers["content-length"].first, let size = Int64(length),
               size > bodyLimit {
                respond(channel, .error(413, "Request body too large"))
                return
            }
            for part in pending {
                switch part {
                case .body(var buffer):
                    guard buffer.readableBytes <= bodyLimit - body.count else {
                        respond(channel, .error(413, "Request body too large"))
                        return
                    }
                    if let bytes = buffer.readBytes(length: buffer.readableBytes) { body.append(contentsOf: bytes) }
                case .end:
                    finishRequest(request, channel: channel)
                case .head: break
                }
            }
            if !finished {
                channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in
                    channel.close(promise: nil)
                }
            }
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is IdleStateHandler.IdleStateEvent, !finished {
            context.close(promise: nil)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func respond(_ channel: any Channel, _ response: SupervisorHTTPResponse) {
        finished = true
        upload = nil
        ingressAuthorizing = false
        ingressPending.removeAll()
        ingressStream?.cancel()
        ingressStream = nil
        rejecting = !inputEnded
        let drain = rejecting
        if drain {
            channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in
                channel.close(promise: nil)
            }
            drainDeadline = channel.eventLoop.scheduleTask(in: .seconds(5)) {
                channel.close(promise: nil)
            }
        }
        task = Task { [weak self] in
            let written = await Self.write(response, to: channel, halfClose: drain)
            guard drain, written else { return }
            channel.eventLoop.execute { [weak self] in
                guard let self else { channel.close(promise: nil); return }
                self.responseFinished = true
                if self.inputEnded { channel.close(promise: nil) }
            }
        }
    }

    private func receiveUpload(_ data: Data, channel: any Channel) {
        guard var current = upload, !current.ended else {
            respond(channel, .error(400, "Invalid upload"))
            return
        }
        do {
            let chunks = try current.decoder.append(data)
            current.pending.append(contentsOf: chunks)
            current.buffered += chunks.reduce(0) { $0 + $1.count }
            guard current.buffered <= 256 * 1024 else {
                throw SupervisorMultipartError.archiveTooLarge
            }
            upload = current
            pumpUpload(channel)
        } catch SupervisorMultipartError.archiveTooLarge {
            respond(channel, .error(413, "Backup upload is too large"))
        } catch {
            respond(channel, .error(400, "Invalid multipart upload"))
        }
    }

    private func finishUpload(channel: any Channel) {
        guard var current = upload, !current.ended else {
            respond(channel, .error(400, "Invalid upload"))
            return
        }
        do {
            let chunks = try current.decoder.finish()
            current.pending.append(contentsOf: chunks)
            current.buffered += chunks.reduce(0) { $0 + $1.count }
            current.ended = true
            upload = current
            pumpUpload(channel)
        } catch SupervisorMultipartError.archiveTooLarge {
            respond(channel, .error(413, "Backup upload is too large"))
        } catch {
            respond(channel, .error(400, "Invalid multipart upload"))
        }
    }

    private func pumpUpload(_ channel: any Channel) {
        guard var current = upload, !current.writing, !current.sealing, let pool = uploadPool else { return }
        if !current.pending.isEmpty {
            let chunk = current.pending.removeFirst()
            current.buffered -= chunk.count
            current.writing = true
            upload = current
            let file = current.file
            pool.runIfActive(eventLoop: channel.eventLoop) { try file.write(chunk) }.whenComplete { [weak self] result in
                guard let self, var current = self.upload, channel.isActive else { return }
                current.writing = false
                self.upload = current
                switch result {
                case .success: self.pumpUpload(channel)
                case .failure:
                    UnifiedLogging.supervisor.error("unable to write Supervisor upload")
                    self.respond(channel, .error(500, "Unable to stage backup upload"))
                }
            }
        } else if current.ended {
            current.sealing = true
            upload = current
            let file = current.file
            pool.runIfActive(eventLoop: channel.eventLoop) { try file.seal() }.whenComplete { [weak self] result in
                guard let self, self.upload != nil, channel.isActive, let request = self.request else { return }
                switch result {
                case .success:
                    self.finished = true
                    self.upload = nil
                    let message = SupervisorHTTPRequest(method: request.method.rawValue, target: request.uri,
                                                        range: nil, body: Data(), upload: file)
                    let handler = self.handler
                    self.task = Task {
                        let response = await handler(message)
                        await Self.write(response, to: channel)
                    }
                case .failure:
                    UnifiedLogging.supervisor.error("unable to seal Supervisor upload")
                    self.respond(channel, .error(500, "Unable to stage backup upload"))
                }
            }
        } else {
            channel.read()
        }
    }

    @discardableResult
    private static func write(_ response: SupervisorHTTPResponse, to channel: any Channel,
                              halfClose: Bool = false) async -> Bool {
        var headers = HTTPHeaders()
        if let contentType = response.contentType, !contentType.isEmpty {
            headers.add(name: "content-type", value: contentType)
        }
        let bodyless = response.status == 204 || response.status == 304
        if !bodyless {
            switch response.body {
            case .data(let data): headers.add(name: "content-length", value: String(data.count))
            case .stream: headers.add(name: "transfer-encoding", value: "chunked")
            }
        }
        headers.add(name: "connection", value: "close")
        for (name, value) in response.headers {
            guard !["content-type", "content-length", "transfer-encoding", "connection"]
                .contains(name.lowercased()) else {
                UnifiedLogging.supervisor.error("invalid Supervisor response header")
                channel.close(promise: nil)
                return false
            }
            headers.add(name: name, value: value)
        }
        let head = HTTPResponseHead(version: .http1_1,
                                    status: HTTPResponseStatus(statusCode: response.status),
                                    headers: headers)
        do {
            try await channel.writeAndFlush(HTTPServerResponsePart.head(head)).get()
            if !bodyless {
                switch response.body {
                case .data(let data):
                    try await write(data, to: channel)
                case .stream(let stream):
                    for try await data in stream {
                        try Task.checkCancellation()
                        try await write(data, to: channel)
                    }
                }
            }
            try await channel.writeAndFlush(HTTPServerResponsePart.end(nil)).get()
            if halfClose {
                try await channel.close(mode: .output).get()
                return true
            }
        } catch {
            if channel.isActive, !(error is CancellationError) {
                UnifiedLogging.supervisor.error("Supervisor HTTP response failed")
            }
        }
        channel.close(promise: nil)
        return false
    }

    private static func write(_ data: Data, to channel: any Channel) async throws {
        var remaining = data[...]
        while !remaining.isEmpty {
            try Task.checkCancellation()
            let count = min(remaining.count, 64 * 1024)
            var buffer = channel.allocator.buffer(capacity: count)
            buffer.writeBytes(remaining.prefix(count))
            try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buffer))).get()
            remaining = remaining.dropFirst(count)
        }
    }

    private func authenticateGuest(_ headers: HTTPHeaders, token: [UInt8], authorization: [UInt8]) -> Bool {
        let supervisorTokens = headers["x-supervisor-token"]
        if !supervisorTokens.isEmpty {
            return supervisorTokens.count == 1 && constantTimeEqual(Array(supervisorTokens[0].utf8), token)
        }
        let hassioKeys = headers["x-hassio-key"]
        if !hassioKeys.isEmpty {
            return hassioKeys.count == 1 && constantTimeEqual(Array(hassioKeys[0].utf8), token)
        }
        let authHeaders = headers["authorization"]
        return authHeaders.count == 1 && constantTimeEqual(Array(authHeaders[0].utf8), authorization)
    }

    private func constantTimeEqual(_ candidate: [UInt8], _ expected: [UInt8]) -> Bool {
        guard candidate.count == expected.count else { return false }
        return zip(candidate, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
