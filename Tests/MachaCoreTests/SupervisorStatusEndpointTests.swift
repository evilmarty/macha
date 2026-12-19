import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorStatusEndpointTests: XCTestCase {
    func testStatusUsesRuntimeFactsWithoutClaimingHAOS() async throws {
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let root = try await data(endpoint, "/info")
        XCTAssertTrue(root["hassos"] is NSNull)
        XCTAssertEqual(root["docker"] as? String, "not installed")
        XCTAssertEqual(root["supported"] as? Bool, false)
        XCTAssertEqual(root["hostname"] as? String, "test-host")
        let core = try await data(endpoint, "/core/info")
        XCTAssertEqual(core["ip_address"] as? String, "192.0.2.2")
        XCTAssertEqual(core["port"] as? Int, 9999)
        let network = try await data(endpoint, "/network/info")
        let compatibilityNetwork = try XCTUnwrap(network["docker"] as? [String: String])
        XCTAssertEqual(compatibilityNetwork["address"], "192.0.2.0/24")
        let os = try await data(endpoint, "/os/info")
        XCTAssertEqual(os["version"] as? String, "macOS 26.2")
        XCTAssertEqual(os["update_available"] as? Bool, false)
        XCTAssertEqual(
            SupervisorStatusEndpoint.hostOperatingSystemString(.init(majorVersion: 26, minorVersion: 2, patchVersion: 0)),
            "macOS 26.2"
        )
        XCTAssertEqual(
            SupervisorStatusEndpoint.hostOperatingSystemString(.init(majorVersion: 15, minorVersion: 3, patchVersion: 1)),
            "macOS 15.3.1"
        )
    }

    func testOptionsAreValidatedBeforeUpdatingStatus() async throws {
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let invalid = await endpoint.response(to: request(
            "/supervisor/options", method: "POST",
            body: #"{"timezone":"Australia/Sydney","diagnostics":true}"#
        ))
        XCTAssertEqual(invalid.status, 400)
        var info = try await data(endpoint, "/supervisor/info")
        XCTAssertEqual(info["timezone"] as? String, "UTC")
        let updated = await endpoint.response(to: request(
            "/supervisor/options", method: "POST",
            body: #"{"timezone":"Australia/Sydney","country":"AU","diagnostics":false}"#
        ))
        XCTAssertEqual(updated.status, 200)
        info = try await data(endpoint, "/supervisor/info")
        XCTAssertEqual(info["timezone"] as? String, "Australia/Sydney")
        XCTAssertEqual(info["country"] as? String, "AU")
        let update = await endpoint.response(to: request("/supervisor/update", method: "POST"))
        XCTAssertEqual(update.status, 400)
    }

    func testCoreUpdatesPortAndSSLWithoutAcceptingCredentials() async throws {
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let update = await endpoint.response(to: request(
            "/core/options", method: "POST", body: #"{"port":8443,"ssl":true,"refresh_token":null}"#
        ))
        XCTAssertEqual(update.status, 200)
        let invalid = await endpoint.response(to: request(
            "/core/options", method: "POST", body: #"{"port":8123,"refresh_token":"secret"}"#
        ))
        XCTAssertEqual(invalid.status, 400)
        let booleanPort = await endpoint.response(to: request(
            "/core/options", method: "POST", body: #"{"port":true}"#
        ))
        XCTAssertEqual(booleanPort.status, 400)
        let info = try await data(endpoint, "/core/info")
        XCTAssertEqual(info["port"] as? Int, 8443)
        XCTAssertEqual(info["ssl"] as? Bool, true)
    }

    func testAppRoutesAreNotHandledAsStatusRequests() async {
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let apps = await endpoint.response(to: request("/addons"))
        XCTAssertEqual(apps.status, 404)
        let store = await endpoint.response(to: request("/store"))
        XCTAssertEqual(store.status, 404)
    }

    func testSupervisorInfoIncludesV1Fields() async throws {
        let facts = SupervisorStatusEndpoint.Facts(
            supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2",
            image: "example/core", guestAddress: "192.0.2.2", gateway: "192.0.2.1",
            subnet: "192.0.2.0/24", hostname: "test-host", operatingSystem: "macOS",
            architecture: "aarch64", port: 8123, ssl: false, diskFree: 1, diskTotal: 3,
            diskUsed: 2, healthy: true, internetAvailable: false,
            addons: [
                .init(name: "File Editor", slug: "core_configurator", version: "5.8.0",
                      versionLatest: "5.8.0", updateAvailable: false, state: "started",
                      repository: "core", icon: true)
            ],
            addonsRepositories: [
                .init(name: "Home Assistant Apps", slug: "core")
            ]
        )
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { facts }
        let info = try await data(endpoint, "/supervisor/info")
        XCTAssertEqual(info["wait_boot"] as? Int, 5)
        XCTAssertTrue(info["version_url"] is NSNull)
        XCTAssertTrue(info["os_update_repo"] is NSNull)
        let addons = try XCTUnwrap(info["addons"] as? [[String: Any]])
        XCTAssertEqual(addons.count, 1)
        XCTAssertEqual(addons[0]["slug"] as? String, "core_configurator")
        XCTAssertEqual(addons[0]["name"] as? String, "File Editor")
        XCTAssertEqual(addons[0]["state"] as? String, "started")
        XCTAssertEqual(addons[0]["icon"] as? Bool, true)
        let repos = try XCTUnwrap(info["addons_repositories"] as? [[String: Any]])
        XCTAssertEqual(repos.count, 1)
        XCTAssertEqual(repos[0]["slug"] as? String, "core")
        XCTAssertEqual(repos[0]["name"] as? String, "Home Assistant Apps")
    }

    func testSupervisorAndCoreOptionsPersistAcrossRestarts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)

        let first = try SupervisorStatusEndpoint(timezone: "UTC", directory: directory) { Self.facts }
        let svUpdate = await first.response(to: request(
            "/supervisor/options", method: "POST",
            body: #"{"timezone":"Australia/Sydney","country":"AU"}"#
        ))
        XCTAssertEqual(svUpdate.status, 200)
        let coreUpdate = await first.response(to: request(
            "/core/options", method: "POST",
            body: #"{"port":8443,"ssl":true}"#
        ))
        XCTAssertEqual(coreUpdate.status, 200)

        let reloaded = try SupervisorStatusEndpoint(timezone: "UTC", directory: directory) { Self.facts }
        let svInfo = try await data(reloaded, "/supervisor/info")
        XCTAssertEqual(svInfo["timezone"] as? String, "Australia/Sydney")
        XCTAssertEqual(svInfo["country"] as? String, "AU")
        let coreInfo = try await data(reloaded, "/core/info")
        XCTAssertEqual(coreInfo["port"] as? Int, 8443)
        XCTAssertEqual(coreInfo["ssl"] as? Bool, true)
        let tz = await reloaded.currentTimezone
        let port = await reloaded.currentCorePort
        let ssl = await reloaded.currentCoreSSL
        XCTAssertEqual(tz, "Australia/Sydney")
        XCTAssertEqual(port, 8443)
        XCTAssertEqual(ssl, true)
    }

    func testHostInfoPopulatesTimeFields() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1_766_127_892.5)
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC", now: { fixedDate }) { Self.facts }
        let host = try await data(endpoint, "/host/info")
        XCTAssertEqual(host["timezone"] as? String, "UTC")
        XCTAssertEqual(host["dt_utc"] as? String, "2025-12-19T07:04:52.500Z")
        XCTAssertEqual(host["dt_synchronized"] as? Bool, true)
        XCTAssertEqual(host["use_ntp"] as? Bool, true)
    }

    nonisolated private static let facts = SupervisorStatusEndpoint.Facts(
        supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2",
        image: "example/core", guestAddress: "192.0.2.2", gateway: "192.0.2.1",
        subnet: "192.0.2.0/24", hostname: "test-host", operatingSystem: "macOS 26.2",
        architecture: "aarch64", port: 9999, ssl: false, diskFree: 1, diskTotal: 3,
        diskUsed: 2, healthy: true, internetAvailable: false
    )

    private func data(_ endpoint: SupervisorStatusEndpoint, _ path: String) async throws -> [String: Any] {
        let response = await endpoint.response(to: request(path))
        XCTAssertEqual(response.status, 200)
        guard case .data(let body) = response.body,
              let outer = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let data = outer["data"] as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    private func request(_ path: String, method: String = "GET", body: String = "") -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: method, target: path, range: nil, body: Data(body.utf8))
    }
}
