import Foundation
import XCTest
@testable import MachaCore

final class SupervisorIngressTests: XCTestCase {
    func testPanelConfigurationSurvivesRegistryReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let definition = try SupervisorAppDefinition(slug: "core_editor", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app", "ingress": true,
            "name": "Editor", "panel_icon": "mdi:wrench", "ingress_stream": true
        ])
        func save() async throws {
            let registry = try SupervisorAppRegistry(directory: directory)
            let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
            try await registry.register(record)
            try await registry.configure(record.slug, options: Data(#"{"setting":true}"#.utf8), panel: true)
        }
        try await save()
        let reopened = try SupervisorAppRegistry(directory: directory)
        let record = try await reopened.get("core_editor")
        XCTAssertEqual(record?.ingress?.panel, true)
        XCTAssertEqual(record?.ingress?.stream, true)
        XCTAssertEqual(record?.ingress?.title, "Editor")
        XCTAssertEqual(record?.options, Data(#"{"setting":true}"#.utf8))
    }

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
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app", "ingress": true,
            "name": "Editor", "panel_icon": "mdi:wrench", "panel_admin": false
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
        func panel(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
            guard case .data(let data) = response.body,
                  let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = envelope["data"] as? [String: Any],
                  let panels = result["panels"] as? [String: [String: Any]],
                  let editor = panels["core_editor"] else {
                throw CocoaError(.coderInvalidValue)
            }
            return editor
        }
        let initialPanel = try panel(await ingress.response(to: request("/ingress/panels")))
        XCTAssertEqual(initialPanel["title"] as? String, "Editor")
        XCTAssertEqual(initialPanel["icon"] as? String, "mdi:wrench")
        XCTAssertEqual(initialPanel["admin"] as? Bool, false)
        XCTAssertEqual(initialPanel["enable"] as? Bool, false)
        try await registry.configure(record.slug, options: Data(#"{"setting":true}"#.utf8), panel: true)
        let enabledPanel = try panel(await ingress.response(to: request("/ingress/panels")))
        XCTAssertEqual(enabledPanel["enable"] as? Bool, true)
        let configured = try await registry.get(record.slug)
        XCTAssertEqual(configured?.ingress?.icon, "mdi:wrench")
        XCTAssertEqual(configured?.options, Data(#"{"setting":true}"#.utf8))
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
        XCTAssertEqual(revoked.status, 503)
    }

    func testNonAdminReceivesForbiddenForAdminPanelAndPlaceholderSessionResolvesOnFirstUse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let runtime = SupervisorAppRuntime(registry: registry, data: data,
                                           launch: { _, _ in throw SupervisorAppRuntimeError.unavailable },
                                           report: { _ in })
        actor LookupState {
            var fail = true
            let nonAdmin = SupervisorIngressUser(id: "member", name: "Member", username: "member",
                                                 groups: ["system-users"], active: true, admin: false)
            func resolve(_ id: String) throws -> SupervisorIngressUser? {
                if fail { throw URLError(.cannotConnectToHost) }
                return id == nonAdmin.id ? nonAdmin : nil
            }
            func setFail(_ value: Bool) { fail = value }
        }
        let lookup = LookupState()
        let ingress = SupervisorIngress { id in try await lookup.resolve(id) }
        await ingress.attach(runtime)
        let definition = try SupervisorAppDefinition(slug: "core_admin", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app", "ingress": true,
            "name": "Admin App", "panel_icon": "mdi:shield", "panel_admin": true
        ])
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "b", count: 64))
        try await registry.register(record)
        let ingressURL = try await ingress.url(for: record)
        let url = try XCTUnwrap(ingressURL)
        let path = url.replacingOccurrences(of: "/api/hassio_ingress/", with: "/ingress/")

        let created = await ingress.response(to: SupervisorHTTPRequest(
            method: "POST", target: "/ingress/session", range: nil,
            body: Data(#"{"user_id":"member"}"#.utf8)
        ))
        XCTAssertEqual(created.status, 200)
        guard case .data(let body) = created.body,
              let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let info = object["data"] as? [String: Any],
              let session = info["session"] as? String else {
            return XCTFail("Expected placeholder session token")
        }

        await lookup.setFail(false)
        let forbidden = await ingress.response(to: SupervisorHTTPRequest(
            method: "GET", target: path, range: nil, body: Data(),
            forwardHeaders: ["cookie": "ingress_session=\(session)"]
        ))
        XCTAssertEqual(forbidden.status, 403)
    }
}
