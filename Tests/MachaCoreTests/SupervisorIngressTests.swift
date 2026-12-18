import Foundation
import XCTest
@testable import MachaCore

final class SupervisorIngressTests: XCTestCase {
    func testSessionAndAppAuthorization() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let runtime = SupervisorAppRuntime(registry: registry, data: data,
                                           launch: { _, _ in throw SupervisorAppRuntimeError.unavailable },
                                           report: { _ in })
        let user = SupervisorIngressUser(id: "user", name: nil, username: nil, groups: [],
                                        active: true, admin: true)
        let ingress = SupervisorIngress { id in id == user.id ? user : nil }
        await ingress.attach(runtime)
        let definition = try SupervisorAppDefinition(slug: "core_editor", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app", "ingress": true
        ])
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        try await registry.register(record)
        let ingressURL = try await ingress.url(for: record)
        let url = try XCTUnwrap(ingressURL)
        let path = url.replacingOccurrences(of: "/api/hassio_ingress/", with: "/ingress/")
        func request(_ target: String, method: String = "GET", body: String = "",
                     cookie: String? = nil) -> SupervisorHTTPRequest {
            SupervisorHTTPRequest(method: method, target: target, range: nil, body: Data(body.utf8),
                                  forwardHeaders: cookie.map { ["cookie": $0] } ?? [:])
        }
        let missing = await ingress.response(to: request(path))
        let invalid = await ingress.response(to: request(path, cookie: "ingress_session=invalid"))
        let malformed = await ingress.response(to: request("/ingress/session", method: "POST", body: "bad"))
        XCTAssertEqual(missing.status, 401)
        XCTAssertEqual(invalid.status, 401)
        XCTAssertEqual(malformed.status, 400)
        let created = await ingress.response(to: request("/ingress/session", method: "POST",
                                                          body: #"{"user_id":"user"}"#))
        guard case .data(let data) = created.body,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = object["data"] as? [String: Any],
              let session = info["session"] as? String else {
            return XCTFail("Session response missing")
        }
        let cookie = "ingress_session=\(session)"
        let stopped = await ingress.response(to: request(path, cookie: cookie))
        let traversal = await ingress.response(to: request(path + "%2e%2e/other", cookie: cookie))
        XCTAssertEqual(stopped.status, 503)
        XCTAssertEqual(traversal.status, 400)
        await ingress.revoke(record.slug)
        let revoked = await ingress.response(to: request(path, cookie: cookie))
        XCTAssertEqual(revoked.status, 404)
    }
}
