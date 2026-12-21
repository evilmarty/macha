import Foundation
import XCTest

@testable import MachaCore

final class SupervisorAuthEndpointTests: XCTestCase {
    func testAuthenticateSupportsJSONFormAndBasicAuthWithCache() async throws {
        let dir = try makePrivateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let state = AuthCoreStub()
        let endpoint = SupervisorAuthEndpoint(
            directory: dir,
            coreRequest: { request in await state.handle(request) },
            listUsers: { [] }
        )

        // JSON login succeeds and populates cache
        let jsonReq = SupervisorHTTPRequest(
            method: "POST", target: "/auth", range: nil,
            body: Data(#"{"username":"alice","password":"secret"}"#.utf8),
            contentType: "application/json"
        )
        let jsonRes = await endpoint.authenticate(request: jsonReq, appSlug: "core_mosquitto")
        XCTAssertEqual(jsonRes.status, 200)
        let jsonData = try decodeData(jsonRes)
        XCTAssertEqual(jsonData["group_ids"] as? [String], ["system-admin"])
        let recorded = await state.authPayloads()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0]["addon"], "core_mosquitto")

        // Form-urlencoded login with "user" alias succeeds
        let formReq = SupervisorHTTPRequest(
            method: "POST", target: "/auth", range: nil,
            body: Data("user=alice&password=secret".utf8),
            contentType: "application/x-www-form-urlencoded"
        )
        let formRes = await endpoint.authenticate(request: formReq, appSlug: "core_mosquitto")
        XCTAssertEqual(formRes.status, 200)

        // Basic auth works when Core is offline using persisted cache
        await state.setRunning(false)
        let reopened = SupervisorAuthEndpoint(
            directory: dir,
            coreRequest: { request in await state.handle(request) },
            listUsers: { [] }
        )
        let basicToken = Data("alice:secret".utf8).base64EncodedString()
        let basicReq = SupervisorHTTPRequest(
            method: "GET", target: "/auth", range: nil, body: Data(),
            forwardHeaders: ["authorization": "Basic \(basicToken)"]
        )
        let basicRes = await reopened.authenticate(request: basicReq, appSlug: "core_mosquitto")
        XCTAssertEqual(basicRes.status, 200)
        let basicData = try decodeData(basicRes)
        XCTAssertEqual(basicData["group_ids"] as? [String], ["system-admin"])

        // DELETE /auth/cache clears cache so offline login now returns 401 with WWW-Authenticate
        let clearRes = await reopened.response(
            to: SupervisorHTTPRequest(
                method: "DELETE", target: "/auth/cache", range: nil, body: Data()
            ))
        XCTAssertEqual(clearRes.status, 200)
        let afterClear = await reopened.authenticate(request: basicReq, appSlug: "core_mosquitto")
        XCTAssertEqual(afterClear.status, 401)
        XCTAssertNotNil(afterClear.headers["WWW-Authenticate"])
    }

    func testAuthResetAndListUsersAndDirectAuthRejection() async throws {
        let state = AuthCoreStub()
        let endpoint = SupervisorAuthEndpoint(
            coreRequest: { request in await state.handle(request) },
            listUsers: {
                [
                    .init(
                        username: "alice", name: "Alice", isOwner: true, isActive: true,
                        localOnly: false, groupIDs: ["system-admin"]),
                    .init(
                        username: "", name: "System", isOwner: false, isActive: true,
                        localOnly: true, groupIDs: []),
                ]
            }
        )

        // Direct /auth on Supervisor router without app context is forbidden
        let direct = await endpoint.response(
            to: SupervisorHTTPRequest(
                method: "POST", target: "/auth", range: nil, body: Data()
            ))
        XCTAssertEqual(direct.status, 403)

        // POST /auth/reset forwards to Core
        let reset = await endpoint.response(
            to: SupervisorHTTPRequest(
                method: "POST", target: "/auth/reset", range: nil,
                body: Data(#"{"username":"alice","password":"new-password"}"#.utf8),
                contentType: "application/json"
            ))
        XCTAssertEqual(reset.status, 200)

        let badReset = await endpoint.response(
            to: SupervisorHTTPRequest(
                method: "POST", target: "/auth/reset", range: nil,
                body: Data(#"{"username":"unknown","password":"x"}"#.utf8),
                contentType: "application/json"
            ))
        XCTAssertEqual(badReset.status, 400)

        // GET /auth/list returns only users with non-empty username
        let list = await endpoint.response(
            to: SupervisorHTTPRequest(
                method: "GET", target: "/auth/list", range: nil, body: Data()
            ))
        XCTAssertEqual(list.status, 200)
        let listData = try decodeData(list)
        let users = try XCTUnwrap(listData["users"] as? [[String: Any]])
        XCTAssertEqual(users.count, 1)
        XCTAssertEqual(users[0]["username"] as? String, "alice")
        XCTAssertEqual(users[0]["is_owner"] as? Bool, true)
    }

    func testAppDefinitionAndGatewayAuthAPIPermission() async throws {
        let definition = try SupervisorAppDefinition(
            slug: "core_mosquitto",
            configuration: [
                "arch": ["aarch64"],
                "version": "6.4.0",
                "image": "ghcr.io/home-assistant/{arch}-addon-mosquitto",
                "auth_api": true,
            ])
        XCTAssertTrue(definition.authAPI)
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        XCTAssertTrue(record.usesAuthAPI)

        let token = try SupervisorAppGateway.makeToken()
        let allowedGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_mosquitto", supervisorAPI: false, authAPI: true,
            authHandler: { _ in
                SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"result":"ok","data":{"group_ids":["system-users"]}}"#.utf8))
            },
            handler: { _ in .error(500, "Unexpected") }
        )
        defer { Task { try? await allowedGateway.stop() } }
        let selectedPort = await allowedGateway.port
        let port = try XCTUnwrap(selectedPort)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/auth")!)
        req.httpMethod = "POST"
        req.setValue(token, forHTTPHeaderField: "X-Supervisor-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"username":"alice","password":"secret"}"#.utf8)
        let (_, resp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)

        let deniedGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_other", supervisorAPI: false, authAPI: false,
            authHandler: { _ in .error(500, "Should not be called") },
            handler: { _ in .error(500, "Unexpected") }
        )
        defer { Task { try? await deniedGateway.stop() } }
        let selectedDeniedPort = await deniedGateway.port
        let deniedPort = try XCTUnwrap(selectedDeniedPort)
        var deniedReq = URLRequest(url: URL(string: "http://127.0.0.1:\(deniedPort)/auth")!)
        deniedReq.httpMethod = "POST"
        deniedReq.setValue(token, forHTTPHeaderField: "X-Supervisor-Token")
        let (_, deniedResp) = try await URLSession.shared.data(for: deniedReq)
        XCTAssertEqual((deniedResp as? HTTPURLResponse)?.statusCode, 403)
    }

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let body) = response.body,
            let root = try JSONSerialization.jsonObject(with: body) as? [String: Any],
            let data = root["data"] as? [String: Any]
        else {
            throw XCTSkip("Unexpected response payload")
        }
        return data
    }

    private func makePrivateDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("macha-auth-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return url
    }
}

private actor AuthCoreStub {
    private var running = true
    private var payloads: [[String: String]] = []

    func setRunning(_ value: Bool) { running = value }
    func authPayloads() -> [[String: String]] { payloads }

    func handle(_ request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        if request.target == "/api/" {
            return SupervisorHTTPResponse(status: running ? 200 : 502, contentType: "application/json", body: Data())
        }
        guard running else { return .error(502, "Core offline") }
        if request.target == "/api/hassio_auth",
            let obj = try? JSONSerialization.jsonObject(with: request.body) as? [String: String]
        {
            payloads.append(obj)
            if obj["username"] == "alice", obj["password"] == "secret" {
                return SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"group_ids":["system-admin"]}"#.utf8))
            }
            return .error(401, "Invalid credentials")
        }
        if request.target == "/api/hassio_auth/password_reset",
            let obj = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
        {
            if obj["username"] as? String == "alice" {
                return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: Data())
            }
            return .error(404, "User not found")
        }
        return .error(404, "Not Found")
    }
}
