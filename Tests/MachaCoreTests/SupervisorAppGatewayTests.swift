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
            },
            handler: { request in
                SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(request.target.utf8))
            }
        )
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            let missingToken = try await request(port: port, path: "/supervisor/ping")
            XCTAssertEqual(missingToken.status, 401)
            let invalidToken = try await request(
                port: port, path: "/supervisor/ping", token: String(repeating: "a", count: 64))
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
                SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"result":"ok","data":{"enabled":true}}"#.utf8))
            }, handler: { _ in .error(500, "Unexpected request") }
        )
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            let options = try await request(port: port, path: "/addons/self/options/config", token: token)
            XCTAssertEqual(options.status, 200)
            XCTAssertEqual(options.body, #"{"result":"ok","data":{"enabled":true}}"#)
            for path in [
                "/addons/core_example/options/config", "/addons/core_other/options/config",
                "/addons/self/options/config?other=1",
            ] {
                let denied = try await request(port: port, path: path, token: token)
                XCTAssertEqual(denied.status, 403, path)
            }
            let mutation = try await request(
                port: port, path: "/addons/self/options/config",
                method: "POST", token: token)
            XCTAssertEqual(mutation.status, 403)
            try await gateway.stop()
        } catch {
            try await gateway.stop()
            throw error
        }
    }

    func testHomeAssistantRoleAllowsFullCoreManagementAccess() async throws {
        let token = try SupervisorAppGateway.makeToken()
        for (api, role, expected) in [
            (true, SupervisorAppRole.homeassistant, 200),
            (true, .default, 403), (false, .homeassistant, 403),
        ] {
            let gateway = try await SupervisorAppGateway.start(
                host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
                slug: "core_example", supervisorAPI: api, supervisorRole: role
            ) { request in
                SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(request.target.utf8))
            }
            do {
                let selectedPort = await gateway.port
                let port = try XCTUnwrap(selectedPort)
                for path in [
                    "/core/check", "/core/restart", "/core/options",
                    "/homeassistant/check", "/homeassistant/restart", "/homeassistant/options",
                ] {
                    let result = try await request(port: port, path: path, method: "POST", token: token)
                    XCTAssertEqual(result.status, expected, path)
                }
                let logs = try await request(port: port, path: "/core/logs?lines=10", token: token)
                XCTAssertEqual(logs.status, expected)
                for path in [
                    "/backups/new/partial", "/addons/core_other/stop",
                    "/core/check?extra=1", "/core/%63heck", "/core/api/states",
                ] {
                    let result = try await request(port: port, path: path, method: "POST", token: token)
                    XCTAssertEqual(result.status, 403, path)
                }
            } catch {
                try await gateway.stop()
                throw error
            }
            try await gateway.stop()
        }
    }

    func testElevatedRolesBackupManagerAndAdmin() async throws {
        let token = try SupervisorAppGateway.makeToken()

        // backup role: /backups/* allowed, /addons/* and /auth/* denied
        let backupGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_backup", supervisorAPI: true, supervisorRole: .backup
        ) { request in
            SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(request.target.utf8))
        }
        do {
            let selectedPort = await backupGateway.port
            let port = try XCTUnwrap(selectedPort)
            let backups = try await request(port: port, path: "/backups", token: token)
            XCTAssertEqual(backups.status, 200)
            let create = try await request(port: port, path: "/backups/new/partial", method: "POST", token: token)
            XCTAssertEqual(create.status, 200)
            let addonStop = try await request(port: port, path: "/addons/core_other/stop", method: "POST", token: token)
            XCTAssertEqual(addonStop.status, 403)
            let coreOpt = try await request(port: port, path: "/core/options", method: "POST", token: token)
            XCTAssertEqual(coreOpt.status, 403)
            let authList = try await request(port: port, path: "/auth/list", token: token)
            XCTAssertEqual(authList.status, 403)
        } catch {
            try await backupGateway.stop()
            throw error
        }
        try await backupGateway.stop()

        // manager role: /addons/*, /store, /backups, /core/* allowed; /auth/* denied
        let managerGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_manager", supervisorAPI: true, supervisorRole: .manager
        ) { request in
            SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(request.target.utf8))
        }
        do {
            let selectedPort = await managerGateway.port
            let port = try XCTUnwrap(selectedPort)
            for (method, path) in [
                ("POST", "/addons/core_other/stop"), ("GET", "/store"),
                ("POST", "/backups/new/full"), ("POST", "/core/options"),
                ("GET", "/host/info"),
            ] {
                let res = try await request(port: port, path: path, method: method, token: token)
                XCTAssertEqual(res.status, 200, "\(method) \(path)")
            }
            let authList = try await request(port: port, path: "/auth/list", token: token)
            XCTAssertEqual(authList.status, 403)
        } catch {
            try await managerGateway.stop()
            throw error
        }
        try await managerGateway.stop()

        // admin role: /auth/* also allowed
        let adminGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_admin", supervisorAPI: true, supervisorRole: .admin
        ) { request in
            SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(request.target.utf8))
        }
        do {
            let selectedPort = await adminGateway.port
            let port = try XCTUnwrap(selectedPort)
            let authList = try await request(port: port, path: "/auth/list", token: token)
            XCTAssertEqual(authList.status, 200)
            let authPost = try await request(port: port, path: "/auth", method: "POST", token: token)
            XCTAssertEqual(authPost.status, 200)
            let addonStop = try await request(port: port, path: "/addons/core_other/stop", method: "POST", token: token)
            XCTAssertEqual(addonStop.status, 200)
        } catch {
            try await adminGateway.stop()
            throw error
        }
        try await adminGateway.stop()
    }

    func testUnixSocketRequiresTokenAndRoutesSupervisorRequests() async throws {
        let sockDir = URL(fileURLWithPath: "/tmp/macha-sock-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sockDir, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sockDir) }

        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_example", supervisorAPI: true, supervisorRole: .default,
            socketDirectory: sockDir
        ) { request in
            SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: Data(request.target.utf8))
        }
        let boundSocket = await gateway.socket
        let socketURL = try XCTUnwrap(boundSocket)
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketURL.path))

        do {
            let unauth = try unixSocketRequest(socket: socketURL.path, path: "/info", token: nil)
            XCTAssertTrue(unauth.hasPrefix("HTTP/1.1 401"))

            let authed = try unixSocketRequest(socket: socketURL.path, path: "/info", token: token)
            XCTAssertTrue(authed.hasPrefix("HTTP/1.1 200"))
            XCTAssertTrue(authed.hasSuffix("/info"))

            let forbidden = try unixSocketRequest(
                socket: socketURL.path, path: "/addons/core_other/stop",
                method: "POST", token: token)
            XCTAssertTrue(forbidden.hasPrefix("HTTP/1.1 403"))
        } catch {
            try await gateway.stop()
            throw error
        }
        try await gateway.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
    }

    func testCoreAPIAccessUsesAppPermissionAndPrivateProxy() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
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
                    "body": String(decoding: request.body, as: UTF8.self),
                ]
                return SupervisorHTTPResponse(
                    status: 201, contentType: "application/json",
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
            for path in [
                "/core/api/hassio_auth", "/core/api/hassio/password_reset",
                "/core/api//hassio_auth", "/core/api/hassio_auth/password_reset",
            ] {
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
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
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

    private func request(
        port: Int, path: String, method: String = "GET",
        token: String? = nil
    ) async throws -> (status: Int, body: String) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (
            try XCTUnwrap((response as? HTTPURLResponse)?.statusCode),
            String(decoding: data, as: UTF8.self)
        )
    }

    private func unixSocketRequest(
        socket path: String, path target: String,
        method: String = "GET", token: String?
    ) throws -> String {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: sunPathSize) { dest in
                _ = strlcpy(dest, path, sunPathSize)
            }
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED) }
        var raw = "\(method) \(target) HTTP/1.1\r\nHost: supervisor\r\nConnection: close\r\n"
        if let token { raw += "Authorization: Bearer \(token)\r\n" }
        raw += "\r\n"
        let bytes = Array(raw.utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            response.append(buffer, count: n)
        }
        return String(decoding: response, as: UTF8.self)
    }
}
