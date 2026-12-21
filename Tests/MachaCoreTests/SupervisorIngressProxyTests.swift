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
        if head.uri == "/no-content" {
            var headers = HTTPHeaders()
            headers.add(name: "x-custom-resp", value: "ok")
            context.write(
                wrapOutboundOut(
                    .head(
                        HTTPResponseHead(
                            version: .http1_1, status: .noContent,
                            headers: headers))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            return
        }
        if head.uri == "/large" {
            let chunk = Data(repeating: 0x5A, count: 1024 * 1024)
            let totalChunks = 17
            var headers = HTTPHeaders()
            headers.add(name: "content-length", value: String(chunk.count * totalChunks))
            headers.add(name: "content-type", value: "application/octet-stream")
            context.write(
                wrapOutboundOut(
                    .head(
                        HTTPResponseHead(
                            version: .http1_1, status: .ok,
                            headers: headers))), promise: nil)
            for _ in 0..<totalChunks {
                var buffer = context.channel.allocator.buffer(capacity: chunk.count)
                buffer.writeBytes(chunk)
                context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            }
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            return
        }
        let payload = [
            "cookie": head.headers["cookie"].first ?? "",
            "identity": head.headers["x-remote-user-id"].first ?? "",
            "prefix": head.headers["x-ingress-path"].first ?? "",
            "authorization": head.headers["authorization"].first ?? "",
            "accept_language": head.headers["accept-language"].first ?? "",
            "x_csrf_token": head.headers["x-csrf-token"].first ?? "",
            "x_custom": head.headers["x-custom-header"].first ?? "",
            "supervisor_token": head.headers["x-supervisor-token"].first ?? "",
        ]
        let bytes = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        var buffer = context.channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        var headers = HTTPHeaders()
        headers.add(name: "content-length", value: String(bytes.count))
        headers.add(name: "content-type", value: "application/json")
        headers.add(name: "location", value: "http://127.0.0.1:1/should-not-follow")
        headers.add(name: "access-control-allow-origin", value: "*")
        headers.add(name: "x-app-header", value: "preserved")
        context.write(
            wrapOutboundOut(
                .head(
                    HTTPResponseHead(
                        version: .http1_1, status: .found,
                        headers: headers))), promise: nil)
        if head.method != .HEAD {
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}

final class SupervisorIngressProxyTests: XCTestCase {
    private func collect(_ body: SupervisorHTTPResponse.Body) async throws -> Data {
        switch body {
        case .data(let data): return data
        case .stream(let stream):
            var result = Data()
            for try await chunk in stream { result.append(chunk) }
            return result
        }
    }

    func testForwardsVerifiedIdentityAndCustomHeadersWithoutLeakingSessionOrFollowingRedirects() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listener = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.pipeline.configureHTTPServerPipeline().flatMap {
                channel.pipeline.addHandler(IngressTestServer())
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        do {
            let port = try XCTUnwrap(listener.localAddress?.port.flatMap(UInt16.init(exactly:)))
            let user = SupervisorIngressUser(
                id: "verified", name: nil, username: nil, groups: [],
                active: true, admin: true)
            let request = SupervisorHTTPRequest(
                method: "GET", target: "/ingress/token/", range: nil, body: Data(),
                forwardHeaders: [
                    "cookie": "ingress_session=secret; app_cookie=value",
                    "x-remote-user-id": "forged",
                    "x-supervisor-token": "leaked",
                    "authorization": "Bearer app-secret",
                    "accept-language": "en-US",
                    "x-csrf-token": "csrf-123",
                    "x-custom-header": "custom-val",
                ]
            )
            let response = try await SupervisorIngressProxy().forward(
                request, address: "127.0.0.1", port: port, path: "/", query: nil, token: "token", user: user
            )
            XCTAssertEqual(response.status, 302)
            XCTAssertEqual(response.headers["x-accel-buffering"], "no")
            XCTAssertEqual(response.headers["access-control-allow-origin"], "*")
            XCTAssertEqual(response.headers["x-app-header"], "preserved")
            let data = try await collect(response.body)
            guard let result = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
                throw SupervisorIngressProxyError.invalidResponse
            }
            XCTAssertEqual(result["cookie"], "app_cookie=value")
            XCTAssertEqual(result["identity"], "verified")
            XCTAssertEqual(result["prefix"], "/api/hassio_ingress/token")
            XCTAssertEqual(result["authorization"], "Bearer app-secret")
            XCTAssertEqual(result["accept_language"], "en-US")
            XCTAssertEqual(result["x_csrf_token"], "csrf-123")
            XCTAssertEqual(result["x_custom"], "custom-val")
            XCTAssertEqual(result["supervisor_token"], "")

            let noContent = try await SupervisorIngressProxy().forward(
                SupervisorHTTPRequest(method: "GET", target: "/ingress/token/no-content", range: nil, body: Data()),
                address: "127.0.0.1", port: port, path: "/no-content", query: nil, token: "token", user: user
            )
            XCTAssertEqual(noContent.status, 204)
            XCTAssertNil(noContent.contentType)
            XCTAssertEqual(noContent.headers["x-custom-resp"], "ok")

            let large = try await SupervisorIngressProxy().forward(
                SupervisorHTTPRequest(method: "GET", target: "/ingress/token/large", range: nil, body: Data()),
                address: "127.0.0.1", port: port, path: "/large", query: nil, token: "token", user: user
            )
            XCTAssertEqual(large.status, 200)
            let largeData = try await collect(large.body)
            XCTAssertEqual(largeData.count, 17 * 1024 * 1024)

            try await listener.close().get()
            try await group.shutdownGracefully()
        } catch {
            try? await listener.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }
}
