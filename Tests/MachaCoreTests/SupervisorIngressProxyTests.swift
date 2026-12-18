import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
@testable import MachaCore

private final class IngressTestServer: ChannelInboundHandler, Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .head(let head) = unwrapInboundIn(data) else { return }
        let payload = [
            "cookie": head.headers["cookie"].first ?? "",
            "identity": head.headers["x-remote-user-id"].first ?? "",
            "prefix": head.headers["x-ingress-path"].first ?? "",
            "authorization": head.headers["authorization"].first ?? ""
        ]
        let bytes = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        var buffer = context.channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        var headers = HTTPHeaders()
        headers.add(name: "content-length", value: String(bytes.count))
        headers.add(name: "content-type", value: "application/json")
        headers.add(name: "location", value: "http://127.0.0.1:1/should-not-follow")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .found,
                                                            headers: headers))), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}

final class SupervisorIngressProxyTests: XCTestCase {
    func testForwardsVerifiedIdentityWithoutLeakingSessionOrFollowingRedirects() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listener = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.pipeline.configureHTTPServerPipeline().flatMap {
                channel.pipeline.addHandler(IngressTestServer())
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        do {
            let port = try XCTUnwrap(listener.localAddress?.port.flatMap(UInt16.init(exactly:)))
            let user = SupervisorIngressUser(id: "verified", name: nil, username: nil, groups: [],
                                             active: true, admin: true)
            let request = SupervisorHTTPRequest(
                method: "GET", target: "/ingress/token/", range: nil, body: Data(),
                forwardHeaders: ["cookie": "ingress_session=secret; app_cookie=value",
                                 "x-remote-user-id": "forged", "authorization": "Bearer secret"]
            )
            let response = try await SupervisorIngressProxy().forward(
                request, address: "127.0.0.1", port: port, path: "/", query: nil, token: "token", user: user
            )
            XCTAssertEqual(response.status, 302)
            guard case .data(let data) = response.body,
                  let result = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
                throw SupervisorIngressProxyError.invalidResponse
            }
            XCTAssertEqual(result["cookie"], "app_cookie=value")
            XCTAssertEqual(result["identity"], "verified")
            XCTAssertEqual(result["prefix"], "/api/hassio_ingress/token")
            XCTAssertEqual(result["authorization"], "")
            try await listener.close().get()
            try await group.shutdownGracefully()
        } catch {
            try? await listener.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }
}
