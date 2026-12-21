import Foundation
import XCTest

@testable import MachaCore

final class SupervisorDiscoveryEndpointTests: XCTestCase {
    func testSendListGetDeleteAndCorePushWithPersistence() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mosquitto = makeRecord(slug: "core_mosquitto", discovery: ["mqtt"], state: .running)
        let stopped = makeRecord(slug: "stopped_app", discovery: ["mqtt"], state: .stopped)
        let other = makeRecord(slug: "other_app", discovery: ["deconz"], state: .running)
        let apps = [mosquitto, stopped, other]
        let pushLog = DiscoveryPushLog()

        let endpoint = SupervisorDiscoveryEndpoint(
            directory: dir,
            installedApps: { apps },
            coreRequest: { req in
                await pushLog.record(req)
                return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: Data())
            }
        )

        // Direct POST (non-app) rejected
        let payload = try JSONSerialization.data(withJSONObject: [
            "service": "mqtt",
            "config": ["host": "core-mosquitto", "port": 1883],
        ])
        let direct = await endpoint.response(to: .init(method: "POST", target: "/discovery", range: nil, body: payload))
        XCTAssertEqual(direct.status, 403)

        // App without permission for service rejected
        let unauthorized = await endpoint.response(
            to: .init(method: "POST", target: "/discovery", range: nil, body: payload),
            appSlug: "other_app"
        )
        XCTAssertEqual(unauthorized.status, 403)

        // Authorized app posts discovery message
        let post1 = await endpoint.response(
            to: .init(method: "POST", target: "/discovery", range: nil, body: payload),
            appSlug: "core_mosquitto"
        )
        XCTAssertEqual(post1.status, 200)
        let uuid = try XCTUnwrap(try decodeData(post1)["uuid"] as? String)
        XCTAssertEqual(uuid.count, 32)

        // Core push received POST without config
        let pushes1 = await pushLog.all()
        XCTAssertEqual(pushes1.count, 1)
        XCTAssertEqual(pushes1[0].method, "POST")
        XCTAssertEqual(pushes1[0].target, "/api/hassio_push/discovery/\(uuid)")
        XCTAssertEqual(pushes1[0].body["addon"], "core_mosquitto")
        XCTAssertEqual(pushes1[0].body["service"], "mqtt")
        XCTAssertEqual(pushes1[0].body["uuid"], uuid)
        XCTAssertNil(pushes1[0].body["config"])

        // Duplicate identical POST returns same UUID without extra push
        let postDup = await endpoint.response(
            to: .init(method: "POST", target: "/discovery", range: nil, body: payload),
            appSlug: "core_mosquitto"
        )
        XCTAssertEqual(postDup.status, 200)
        XCTAssertEqual(try decodeData(postDup)["uuid"] as? String, uuid)
        let pushesAfterDup = await pushLog.all()
        XCTAssertEqual(pushesAfterDup.count, 1)

        // Updated config reuses UUID and pushes update
        let updatedPayload = try JSONSerialization.data(withJSONObject: [
            "service": "mqtt",
            "config": ["host": "core-mosquitto", "port": 8883],
        ])
        let postUpdate = await endpoint.response(
            to: .init(method: "POST", target: "/discovery", range: nil, body: updatedPayload),
            appSlug: "core_mosquitto"
        )
        XCTAssertEqual(postUpdate.status, 200)
        XCTAssertEqual(try decodeData(postUpdate)["uuid"] as? String, uuid)
        let pushesAfterUpdate = await pushLog.all()
        XCTAssertEqual(pushesAfterUpdate.count, 2)

        // Stopped app posts a message — should NOT appear in GET /discovery list
        let stoppedPost = await endpoint.response(
            to: .init(method: "POST", target: "/discovery", range: nil, body: payload),
            appSlug: "stopped_app"
        )
        XCTAssertEqual(stoppedPost.status, 200)

        // GET /discovery lists only running app's message and full services map
        let listRes = await endpoint.response(to: .init(method: "GET", target: "/discovery", range: nil, body: Data()))
        XCTAssertEqual(listRes.status, 200)
        let listData = try decodeData(listRes)
        let discoveryList = try XCTUnwrap(listData["discovery"] as? [[String: Any]])
        XCTAssertEqual(discoveryList.count, 1)
        XCTAssertEqual(discoveryList[0]["addon"] as? String, "core_mosquitto")
        XCTAssertEqual(discoveryList[0]["uuid"] as? String, uuid)
        let cfg = try XCTUnwrap(discoveryList[0]["config"] as? [String: Any])
        XCTAssertEqual(cfg["port"] as? Int, 8883)
        let servicesMap = try XCTUnwrap(listData["services"] as? [String: [String]])
        XCTAssertEqual(servicesMap["mqtt"], ["core_mosquitto", "stopped_app"])
        XCTAssertEqual(servicesMap["deconz"], ["other_app"])

        // GET /discovery/{uuid}
        let getRes = await endpoint.response(
            to: .init(method: "GET", target: "/discovery/\(uuid)", range: nil, body: Data()))
        XCTAssertEqual(getRes.status, 200)
        XCTAssertEqual(try decodeData(getRes)["service"] as? String, "mqtt")

        // Persists across restart
        let reloaded = SupervisorDiscoveryEndpoint(directory: dir, installedApps: { apps })
        let reloadedGet = await reloaded.response(
            to: .init(method: "GET", target: "/discovery/\(uuid)", range: nil, body: Data()))
        XCTAssertEqual(reloadedGet.status, 200)

        // Non-owning app cannot delete
        let wrongDel = await endpoint.response(
            to: .init(method: "DELETE", target: "/discovery/\(uuid)", range: nil, body: Data()),
            appSlug: "other_app"
        )
        XCTAssertEqual(wrongDel.status, 403)

        // Owning app deletes and triggers DELETE push
        let ownerDel = await endpoint.response(
            to: .init(method: "DELETE", target: "/discovery/\(uuid)", range: nil, body: Data()),
            appSlug: "core_mosquitto"
        )
        XCTAssertEqual(ownerDel.status, 200)
        let pushesAfterDel = await pushLog.all()
        XCTAssertEqual(pushesAfterDel.last?.method, "DELETE")
        XCTAssertEqual(pushesAfterDel.last?.target, "/api/hassio_push/discovery/\(uuid)")

        let missing = await endpoint.response(
            to: .init(method: "GET", target: "/discovery/\(uuid)", range: nil, body: Data()))
        XCTAssertEqual(missing.status, 404)
    }

    func testAppDefinitionDiscoveryParsing() throws {
        let valid = try SupervisorAppDefinition(
            slug: "core_mosquitto",
            configuration: [
                "arch": ["aarch64"],
                "version": "1.0.0",
                "image": "ghcr.io/home-assistant/mosquitto-{arch}",
                "discovery": ["mqtt", "my_service-1"],
            ])
        XCTAssertEqual(valid.discovery, ["mqtt", "my_service-1"])

        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "dup_disc",
                configuration: [
                    "arch": ["aarch64"],
                    "version": "1.0.0",
                    "image": "ghcr.io/home-assistant/test-{arch}",
                    "discovery": ["mqtt", "mqtt"],
                ]))
        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "bad_disc",
                configuration: [
                    "arch": ["aarch64"],
                    "version": "1.0.0",
                    "image": "ghcr.io/home-assistant/test-{arch}",
                    "discovery": ["bad/service"],
                ]))
    }

    func testGatewayEnforcesDiscoveryAccess() async throws {
        let allowed = makeRecord(slug: "core_mosquitto", discovery: ["mqtt"], state: .running)
        let denied = makeRecord(slug: "no_disc", discovery: [], state: .running)
        let endpoint = SupervisorDiscoveryEndpoint(installedApps: { [allowed, denied] })

        let tok1 = try SupervisorAppGateway.makeToken()
        let allowedGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: tok1,
            slug: allowed.slug, supervisorAPI: false,
            discovery: allowed.declaredDiscovery,
            discoveryHandler: { req in await endpoint.response(to: req, appSlug: allowed.slug) },
            handler: { _ in .error(404, "Not Found") }
        )
        defer { Task { try? await allowedGateway.stop() } }
        let selectedPort1 = await allowedGateway.port
        let port1 = try XCTUnwrap(selectedPort1)

        var req1 = URLRequest(url: URL(string: "http://127.0.0.1:\(port1)/discovery")!)
        req1.httpMethod = "POST"
        req1.setValue(tok1, forHTTPHeaderField: "X-Supervisor-Token")
        req1.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req1.httpBody = try JSONSerialization.data(withJSONObject: ["service": "mqtt", "config": ["host": "mqtt"]])
        let (_, resp1) = try await URLSession.shared.data(for: req1)
        XCTAssertEqual((resp1 as? HTTPURLResponse)?.statusCode, 200)

        let tok2 = try SupervisorAppGateway.makeToken()
        let deniedGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: tok2,
            slug: denied.slug, supervisorAPI: false,
            discovery: denied.declaredDiscovery,
            discoveryHandler: { req in await endpoint.response(to: req, appSlug: denied.slug) },
            handler: { _ in .error(404, "Not Found") }
        )
        defer { Task { try? await deniedGateway.stop() } }
        let selectedPort2 = await deniedGateway.port
        let port2 = try XCTUnwrap(selectedPort2)

        var req2 = URLRequest(url: URL(string: "http://127.0.0.1:\(port2)/discovery")!)
        req2.httpMethod = "POST"
        req2.setValue(tok2, forHTTPHeaderField: "X-Supervisor-Token")
        let (_, resp2) = try await URLSession.shared.data(for: req2)
        XCTAssertEqual((resp2 as? HTTPURLResponse)?.statusCode, 403)
    }

    private func makeRecord(slug: String, discovery: [String], state: SupervisorAppRecord.State) -> SupervisorAppRecord
    {
        SupervisorAppRecord(
            slug: slug,
            image: "ghcr.io/home-assistant/test",
            imageDigest: "sha256:" + String(repeating: "a", count: 64),
            version: "1.0.0",
            options: Data("{}".utf8),
            discovery: discovery.isEmpty ? nil : discovery,
            state: state
        )
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-discovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected response body")
        }
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(obj["result"] as? String, "ok")
        return try XCTUnwrap(obj["data"] as? [String: Any])
    }
}

private actor DiscoveryPushLog {
    struct Entry: Sendable {
        let method: String
        let target: String
        let body: [String: String]
    }

    private var entries: [Entry] = []

    func record(_ request: SupervisorHTTPRequest) {
        let parsed = (try? JSONSerialization.jsonObject(with: request.body) as? [String: String]) ?? [:]
        entries.append(Entry(method: request.method, target: request.target, body: parsed))
    }

    func all() -> [Entry] { entries }
}
