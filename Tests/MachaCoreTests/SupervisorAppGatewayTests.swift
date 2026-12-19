import Foundation
import XCTest
@testable import MachaCore

final class SupervisorAppGatewayTests: XCTestCase {
    func testOtherGuestCannotUseAValidToken() async throws {
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.2", token: token,
            slug: "core_example", supervisorAPI: true
        ) { _ in .error(500, "Unexpected request") }
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            do {
                _ = try await request(port: port, path: "/supervisor/ping", token: token)
                XCTFail("A different guest must not reach the gateway")
            } catch {}
        } catch {
            try await gateway.stop()
            throw error
        }
        try await gateway.stop()
    }

    func testAppAuthenticationAndAuthorization() async throws {
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_example", supervisorAPI: false,
            selfInfoHandler: { _ in
                SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data("installed".utf8))
            }
        ) { request in
            SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(request.target.utf8))
        }
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            let missingToken = try await request(port: port, path: "/supervisor/ping")
            XCTAssertEqual(missingToken.status, 401)
            let invalidToken = try await request(port: port, path: "/supervisor/ping", token: String(repeating: "a", count: 64))
            XCTAssertEqual(invalidToken.status, 401)
            let info = try await request(port: port, path: "/addons/self/info", token: token)
            XCTAssertEqual(info.status, 200)
            XCTAssertEqual(info.body, "installed")
            let privileged = try await request(port: port, path: "/backups/new/partial", method: "POST", token: token)
            XCTAssertEqual(privileged.status, 403)
            let otherApp = try await request(port: port, path: "/addons/core_other/info", token: token)
            XCTAssertEqual(otherApp.status, 403)
            let coreInfo = try await request(port: port, path: "/core/info", token: token)
            XCTAssertEqual(coreInfo.status, 403)
            let encodedPath = try await request(port: port, path: "/addons/self/%69nfo", token: token)
            XCTAssertEqual(encodedPath.status, 403)
        } catch {
            try await gateway.stop()
            throw error
        }
        try await gateway.stop()
    }

    func testSupervisorPermissionAllowsInformationButNotMutations() async throws {
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_example", supervisorAPI: true
        ) { _ in
            SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data())
        }
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            let allowed = try await request(port: port, path: "/core/info", token: token)
            XCTAssertEqual(allowed.status, 200)
            let legacyAllowed = try await request(port: port, path: "/homeassistant/info", token: token)
            XCTAssertEqual(legacyAllowed.status, 200)
            let denied = try await request(port: port, path: "/core/options", method: "POST", token: token)
            XCTAssertEqual(denied.status, 403)
        } catch {
            try await gateway.stop()
            throw error
        }
        try await gateway.stop()
    }

    func testAppCanReadOnlyItsOwnOptionsConfig() async throws {
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_example", supervisorAPI: false,
            selfOptionsHandler: { _ in
                SupervisorHTTPResponse(status: 200, contentType: "application/json",
                                       body: Data(#"{"result":"ok","data":{"enabled":true}}"#.utf8))
            }, handler: { _ in .error(500, "Unexpected request") }
        )
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            let options = try await request(port: port, path: "/addons/self/options/config", token: token)
            XCTAssertEqual(options.status, 200)
            XCTAssertEqual(options.body, #"{"result":"ok","data":{"enabled":true}}"#)
            for path in ["/addons/core_example/options/config", "/addons/core_other/options/config",
                         "/addons/self/options/config?other=1"] {
                let denied = try await request(port: port, path: path, token: token)
                XCTAssertEqual(denied.status, 403, path)
            }
            let mutation = try await request(port: port, path: "/addons/self/options/config",
                                             method: "POST", token: token)
            XCTAssertEqual(mutation.status, 403)
            try await gateway.stop()
        } catch {
            try await gateway.stop()
            throw error
        }
    }

    func testHomeAssistantRoleOnlyAllowsExplicitCoreOperations() async throws {
        let token = try SupervisorAppGateway.makeToken()
        for (api, role, expected) in [(true, SupervisorAppRole.homeassistant, 200),
                                      (true, .default, 403), (false, .homeassistant, 403)] {
            let gateway = try await SupervisorAppGateway.start(
                host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
                slug: "core_example", supervisorAPI: api, supervisorRole: role
            ) { request in
                SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(request.target.utf8))
            }
            do {
                let selectedPort = await gateway.port
                let port = try XCTUnwrap(selectedPort)
                for path in ["/core/check", "/core/restart", "/homeassistant/check", "/homeassistant/restart"] {
                    let result = try await request(port: port, path: path, method: "POST", token: token)
                    XCTAssertEqual(result.status, expected, path)
                }
                for path in ["/core/options", "/backups/new/partial", "/addons/core_other/stop",
                             "/core/check?extra=1", "/core/%63heck"] {
                    let result = try await request(port: port, path: path, method: "POST", token: token)
                    XCTAssertEqual(result.status, 403, path)
                }
                let wrongMethod = try await request(port: port, path: "/core/check", token: token)
                XCTAssertEqual(wrongMethod.status, 403)
            } catch {
                try await gateway.stop()
                throw error
            }
            try await gateway.stop()
        }
    }

    func testCoreAPIAccessUsesAppPermissionAndPrivateProxy() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = try await SupervisorHTTPTransport.startPrivateSocket(directory: directory) { request in
            do {
                let value: [String: String] = [
                    "method": request.method, "target": request.target,
                    "content_type": request.contentType ?? "",
                    "last_event_id": request.forwardHeaders["last-event-id"] ?? "",
                    "accept_language": request.forwardHeaders["accept-language"] ?? "",
                    "x_custom": request.forwardHeaders["x-custom-header"] ?? "",
                    "authorization": request.forwardHeaders["authorization"] ?? "",
                    "body": String(decoding: request.body, as: UTF8.self)
                ]
                return SupervisorHTTPResponse(status: 201, contentType: "application/json",
                                              body: try JSONSerialization.data(withJSONObject: value),
                                              headers: ["mcp-session-id": "session-1", "x-core-custom": "yes"])
            } catch {
                return .error(500, "Fixture error")
            }
        }
        let proxy = SupervisorCoreAPIProxy(socket: directory.appendingPathComponent("supervisor.sock"))
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_example", supervisorAPI: false, homeAssistantAPI: true,
            coreHandler: { await proxy.response(to: $0) }, handler: { _ in .error(404, "Not found") }
        )
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/core/api/services/light/turn_on?test=1"))
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data(#"{"entity_id":"light.test"}"#.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("17", forHTTPHeaderField: "Last-Event-ID")
            request.setValue("en-AU", forHTTPHeaderField: "Accept-Language")
            request.setValue("custom-value", forHTTPHeaderField: "X-Custom-Header")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (body, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
            XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "mcp-session-id"), "session-1")
            XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "x-core-custom"), "yes")
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
            XCTAssertEqual(value["target"], "/api/services/light/turn_on?test=1")
            XCTAssertEqual(value["method"], "POST")
            XCTAssertEqual(value["content_type"], "application/json")
            XCTAssertEqual(value["last_event_id"], "17")
            XCTAssertEqual(value["accept_language"], "en-AU")
            XCTAssertEqual(value["x_custom"], "custom-value")
            XCTAssertEqual(value["authorization"], "")
            XCTAssertEqual(value["body"], #"{"entity_id":"light.test"}"#)
            for path in ["/core/api/hassio_auth", "/core/api/hassio/password_reset",
                         "/core/api//hassio_auth", "/core/api/hassio_auth/password_reset"] {
                let result = try await self.request(port: port, path: path, token: token)
                XCTAssertEqual(result.status, 403, path)
            }
        } catch {
            try await gateway.stop()
            try await proxy.stop()
            try await core.stop()
            throw error
        }
        try await gateway.stop()
        try await proxy.stop()
        try await core.stop()
    }

    func testCoreEventStreamIsForwardedBeforeItEnds() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let core = try await SupervisorHTTPTransport.startPrivateSocket(directory: directory) { _ in
            SupervisorHTTPResponse(status: 200, contentType: "text/event-stream", stream: stream)
        }
        let proxy = SupervisorCoreAPIProxy(socket: directory.appendingPathComponent("supervisor.sock"))
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_example", supervisorAPI: false, homeAssistantAPI: true,
            coreHandler: { await proxy.response(to: $0) }, handler: { _ in .error(404, "Not found") }
        )
        let finish = Task {
            try await Task.sleep(for: .seconds(2))
            continuation.finish()
        }
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/core/api/stream")))
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            continuation.yield(Data("data: first\n\n".utf8))
            let started = ContinuousClock.now
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            var lines = bytes.lines.makeAsyncIterator()
            let line = try await lines.next()
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(line, "data: first")
            XCTAssertLessThan(started.duration(to: .now), .seconds(1))
            continuation.finish()
            finish.cancel()
        } catch {
            continuation.finish()
            finish.cancel()
            try await gateway.stop()
            try await proxy.stop()
            try await core.stop()
            throw error
        }
        try await gateway.stop()
        try await proxy.stop()
        try await core.stop()
    }

    private func request(port: Int, path: String, method: String = "GET",
                         token: String? = nil) async throws -> (status: Int, body: String) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (try XCTUnwrap((response as? HTTPURLResponse)?.statusCode),
                String(decoding: data, as: UTF8.self))
    }
}
