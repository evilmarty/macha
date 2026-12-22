import Foundation
import XCTest

@testable import MachaCore

final class SupervisorPlatformPluginsEndpointTests: XCTestCase {
    func testOSAndDockerEndpoints() throws {
        let endpoint = SupervisorPlatformPluginsEndpoint()

        // /os/update instructs user to install via System Settings (POST only)
        let osUpdatePost = endpoint.response(to: .init(method: "POST", target: "/os/update", range: nil, body: Data()))
        XCTAssertEqual(osUpdatePost.status, 400)
        if case .data(let body) = osUpdatePost.body {
            XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("System Settings"))
        } else {
            XCTFail("Expected data body for /os/update")
        }
        let osUpdateGet = endpoint.response(to: .init(method: "GET", target: "/os/update", range: nil, body: Data()))
        XCTAssertEqual(osUpdateGet.status, 405)

        // /os/* other mutations return 400
        for path in ["/os/config/sync", "/os/datadisk/move", "/os/boot-slot", "/os/boards/green"] {
            let res = endpoint.response(to: .init(method: "POST", target: path, range: nil, body: Data()))
            XCTAssertEqual(res.status, 400, "Expected 400 for \(path)")
        }

        // /docker/info & /docker/registries
        let dockerInfo = try decodeData(
            endpoint.response(to: .init(method: "GET", target: "/docker/info", range: nil, body: Data())))
        XCTAssertEqual(dockerInfo["version"] as? String, "not installed")
        XCTAssertEqual(dockerInfo["storage"] as? String, "containerization")

        let registries = try decodeData(
            endpoint.response(to: .init(method: "GET", target: "/docker/registries", range: nil, body: Data())))
        XCTAssertTrue(registries.isEmpty)

        XCTAssertEqual(
            endpoint.response(to: .init(method: "POST", target: "/docker/options", range: nil, body: Data())).status,
            400)
        XCTAssertEqual(
            endpoint.response(to: .init(method: "POST", target: "/docker/registries", range: nil, body: Data())).status,
            400)
        XCTAssertEqual(
            endpoint.response(
                to: .init(method: "DELETE", target: "/docker/registries/ghcr.io", range: nil, body: Data())
            ).status, 400)
        XCTAssertEqual(
            endpoint.response(
                to: .init(method: "POST", target: "/docker/migrate-storage-driver", range: nil, body: Data())
            ).status, 400)
    }

    func testPluginInfoStatsAndUnsupportedMutations() throws {
        let endpoint = SupervisorPlatformPluginsEndpoint()

        for plugin in ["dns", "audio", "cli", "multicast", "observer"] {
            let info = try decodeData(
                endpoint.response(to: .init(method: "GET", target: "/\(plugin)/info", range: nil, body: Data())))
            XCTAssertEqual(info["update_available"] as? Bool, false, "Expected update_available=false for \(plugin)")
            if plugin == "cli" {
                XCTAssertEqual(info["version"] as? String, SupervisorCLISocket.bundledVersion)
                XCTAssertEqual(info["version_latest"] as? String, SupervisorCLISocket.bundledVersion)
            }

            let stats = try decodeData(
                endpoint.response(to: .init(method: "GET", target: "/\(plugin)/stats", range: nil, body: Data())))
            XCTAssertEqual(stats["memory_usage"] as? Int, 0, "Expected memory_usage=0 for \(plugin)")

            let update = endpoint.response(
                to: .init(method: "POST", target: "/\(plugin)/update", range: nil, body: Data()))
            XCTAssertEqual(update.status, 400, "Expected 400 for /\(plugin)/update")
        }

        // Static /app/* panel is not bundled
        XCTAssertEqual(
            endpoint.response(to: .init(method: "GET", target: "/app/index.html", range: nil, body: Data())).status, 404
        )
    }

    func testRouterPreservesOSInfoAndDispatchesPlatformPlugins() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-plugins-router-\(UUID().uuidString)")
        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [logsDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: dir) }

        let status = SupervisorStatusEndpoint(timezone: "UTC") {
            .init(
                supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2", image: "example/core",
                guestAddress: "192.0.2.2", gateway: "192.0.2.1", subnet: "192.0.2.0/24",
                hostname: "test-host", operatingSystem: "macOS", architecture: "aarch64",
                port: 8123, ssl: false, diskFree: 1, diskTotal: 3, diskUsed: 2,
                healthy: true, internetAvailable: false)
        }
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: try SupervisorLog(directory: logsDir)),
            jobs: SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: jobsDir)),
            downloads: SupervisorBackupDownloadEndpoint(storage: try SupervisorBackupStorage(directory: backupsDir)),
            status: status,
            platformPlugins: SupervisorPlatformPluginsEndpoint()
        )

        // /os/info still served by SupervisorStatusEndpoint
        let osInfo = try decodeData(
            await router.response(to: .init(method: "GET", target: "/os/info", range: nil, body: Data())))
        XCTAssertEqual(osInfo["version"] as? String, "macOS")

        // /os/update handled by SupervisorPlatformPluginsEndpoint
        let osUpdate = await router.response(to: .init(method: "POST", target: "/os/update", range: nil, body: Data()))
        XCTAssertEqual(osUpdate.status, 400)

        // /dns/info handled by SupervisorPlatformPluginsEndpoint
        let dnsInfo = try decodeData(
            await router.response(to: .init(method: "GET", target: "/dns/info", range: nil, body: Data())))
        XCTAssertEqual(dnsInfo["mdns"] as? Bool, true)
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
