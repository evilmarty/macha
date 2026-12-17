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
        XCTAssertTrue(os["version"] is NSNull)
        let resolution = try await data(endpoint, "/resolution/info")
        XCTAssertEqual(resolution["unsupported"] as? [String], ["os", "docker_configuration", "os_agent"])
        XCTAssertEqual(resolution["unhealthy"] as? [String], [])
        XCTAssertEqual(resolution["issues"] as? [String], [])
        XCTAssertEqual(resolution["checks"] as? [String], [])
        XCTAssertEqual(resolution["suggestions"] as? [String], [])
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

    func testStatusAcceptsEmptyObjectFromCorePassthrough() async {
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let emptyObject = await endpoint.response(to: request("/addons", body: "{}"))
        XCTAssertEqual(emptyObject.status, 200)
        let nonemptyObject = await endpoint.response(to: request("/addons", body: #"{"unexpected":true}"#))
        XCTAssertEqual(nonemptyObject.status, 400)
    }

    nonisolated private static let facts = SupervisorStatusEndpoint.Facts(
        supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2",
        image: "example/core", guestAddress: "192.0.2.2", gateway: "192.0.2.1",
        subnet: "192.0.2.0/24", hostname: "test-host", operatingSystem: "macOS",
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
