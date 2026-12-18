import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

// Both channels and all mutable state use the downstream event loop.
final class SupervisorIngressUpload: @unchecked Sendable {
    private let downstream: any Channel
    private let request: SupervisorHTTPRequest
    private let contentLength: String?
    private let destination: SupervisorIngress.Destination
    private let complete: @Sendable (SupervisorHTTPResponse) -> Void
    private var upstream: (any Channel)?
    private var pending: [ByteBuffer] = []
    private var pendingBytes = 0
    private var writing = false
    private var inputEnded = false
    private var endSent = false
    private var readPending = false
    private var closed = false
    private var responseHead: HTTPResponseHead?
    private var informational = false
    private var responseBody = Data()
    private var timeout: Scheduled<Void>?
    private let maximumBufferedBytes = 256 * 1024
    private let maximumResponseBytes = 16 * 1024 * 1024

    init(downstream: any Channel, request: SupervisorHTTPRequest, contentLength: String?,
         destination: SupervisorIngress.Destination,
         complete: @escaping @Sendable (SupervisorHTTPResponse) -> Void) {
        self.downstream = downstream
        self.request = request
        self.contentLength = contentLength
        self.destination = destination
        self.complete = complete
    }

    func connect() {
        var parsed = in_addr()
        guard inet_pton(AF_INET, destination.address, &parsed) == 1, parsed.s_addr != 0 else {
            fail()
            return
        }
        timeout = downstream.eventLoop.scheduleTask(in: .seconds(15)) { [weak self] in self?.fail() }
        ClientBootstrap(group: downstream.eventLoop).connectTimeout(.seconds(10))
            .channelOption(ChannelOptions.maxMessagesPerRead, value: 1)
            .channelInitializer { [weak self] channel in
                guard let self else { return channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
                return channel.pipeline.addHTTPClientHandlers().flatMap {
                    channel.pipeline.addHandler(IngressUploadResponseHandler(upload: self))
                }
            }
            .connect(host: destination.address, port: Int(destination.port)).whenComplete { [weak self] result in
                guard let self else {
                    if case .success(let channel) = result { channel.close(promise: nil) }
                    return
                }
                self.timeout?.cancel()
                self.timeout = nil
                switch result {
                case .failure: self.fail()
                case .success(let channel):
                    guard !self.closed, self.downstream.isActive else {
                        channel.close(promise: nil)
                        return
                    }
                    self.upstream = channel
                    var headers = HTTPHeaders()
                    headers.add(name: "host", value: "\(self.destination.address):\(self.destination.port)")
                    headers.add(name: "connection", value: "close")
                    if let length = self.contentLength {
                        headers.add(name: "content-length", value: length)
                    } else {
                        headers.add(name: "transfer-encoding", value: "chunked")
                    }
                    if let value = self.request.contentType { headers.add(name: "content-type", value: value) }
                    if let value = self.request.accept { headers.add(name: "accept", value: value) }
                    if let value = self.request.range { headers.add(name: "range", value: value) }
                    for (name, value) in SupervisorIngressProxy.forwardedHeaders(
                        self.request, token: self.destination.token, user: self.destination.user
                    ) {
                        headers.add(name: name, value: value)
                    }
                    let uri = self.destination.path + (self.destination.query.map { "?\($0)" } ?? "")
                    let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: uri, headers: headers)
                    self.writing = true
                    channel.writeAndFlush(HTTPClientRequestPart.head(head)).whenComplete { [weak self] result in
                        guard let self, !self.closed else { return }
                        self.writing = false
                        if case .failure = result { self.fail() } else { self.pump() }
                    }
                }
            }
    }

    func receive(_ buffer: ByteBuffer) {
        guard !closed, !inputEnded else { return }
        guard buffer.readableBytes <= maximumBufferedBytes - pendingBytes else {
            fail()
            return
        }
        pendingBytes += buffer.readableBytes
        pending.append(buffer)
        pump()
    }

    func finishInput() {
        guard !closed, !inputEnded else { return }
        inputEnded = true
        pump()
    }

    func readComplete() {
        readPending = false
        pump()
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        timeout?.cancel()
        timeout = nil
        pending.removeAll()
        upstream?.close(promise: nil)
        upstream = nil
    }

    private func pump() {
        guard !closed, let upstream, !writing else { return }
        if !pending.isEmpty {
            let buffer = pending.removeFirst()
            pendingBytes -= buffer.readableBytes
            writing = true
            upstream.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buffer))).whenComplete { [weak self] result in
                guard let self, !self.closed else { return }
                self.writing = false
                if case .failure = result { self.fail() } else { self.pump() }
            }
        } else if inputEnded && !endSent {
            endSent = true
            writing = true
            upstream.writeAndFlush(HTTPClientRequestPart.end(nil)).whenComplete { [weak self] result in
                guard let self, !self.closed else { return }
                self.writing = false
                if case .failure = result { self.fail() }
            }
        } else if !inputEnded && !readPending {
            readPending = true
            downstream.read()
        }
    }

    fileprivate func received(_ part: HTTPClientResponsePart) {
        guard !closed else { return }
        switch part {
        case .head(let head):
            guard responseHead == nil, !informational else { fail(); return }
            if (100..<200).contains(head.status.code) {
                guard head.status != .switchingProtocols else { fail(); return }
                informational = true
            } else {
                responseHead = head
            }
        case .body(var buffer):
            guard responseHead != nil, buffer.readableBytes <= maximumResponseBytes - responseBody.count,
                  let bytes = buffer.readBytes(length: buffer.readableBytes) else { fail(); return }
            responseBody.append(contentsOf: bytes)
        case .end:
            if informational {
                informational = false
                return
            }
            guard let head = responseHead else { fail(); return }
            var headers: [String: String] = [:]
            for name in ["cache-control", "content-disposition", "content-range", "etag", "last-modified",
                         "location", "set-cookie", "vary", "www-authenticate"] {
                if let value = head.headers[name].first { headers[name] = value }
            }
            let response = SupervisorHTTPResponse(status: Int(head.status.code),
                                                  contentType: head.headers["content-type"].first
                                                    ?? "application/octet-stream",
                                                  body: responseBody, headers: headers)
            cancel()
            complete(response)
        }
    }

    fileprivate func fail() {
        guard !closed else { return }
        NSLog("macha: streaming ingress request failed")
        cancel()
        complete(.error(502, "Ingress request failed"))
    }
}

private final class IngressUploadResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    private weak var upload: SupervisorIngressUpload?

    init(upload: SupervisorIngressUpload) { self.upload = upload }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        upload?.received(unwrapInboundIn(data))
    }

    func channelInactive(context: ChannelHandlerContext) {
        upload?.fail()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        upload?.fail()
        context.close(promise: nil)
    }
}
