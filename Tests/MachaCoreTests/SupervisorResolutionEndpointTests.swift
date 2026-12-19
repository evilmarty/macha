import Foundation
import XCTest
@testable import MachaCore

final class SupervisorResolutionEndpointTests: XCTestCase {
    func testResolutionInfoAndCheckOptionsPersistence() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let endpoint = SupervisorResolutionEndpoint(directory: dir, isHealthy: { true }, freeSpaceBytes: { 10_000_000_000 })

        let infoRes = await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data()))
        XCTAssertEqual(infoRes.status, 200)
        let info = try decodeData(infoRes)
        XCTAssertEqual(info["unsupported"] as? [String], ["os", "docker_configuration", "os_agent"])
        XCTAssertEqual(info["unhealthy"] as? [String], [])
        XCTAssertEqual((info["issues"] as? [[String: Any]])?.count, 0)
        let checks = try XCTUnwrap(info["checks"] as? [[String: Any]])
        XCTAssertEqual(checks.map { $0["slug"] as? String }, ["free_space", "backups", "core_security"])
        XCTAssertTrue(checks.allSatisfy { $0["enabled"] as? Bool == true })

        // Disable free_space check
        let disableBody = try JSONSerialization.data(withJSONObject: ["enabled": false])
        let disableRes = await endpoint.response(to: .init(
            method: "POST", target: "/resolution/check/free_space/options", range: nil, body: disableBody
        ))
        XCTAssertEqual(disableRes.status, 200)

        // Unknown check returns 404
        let unknownCheck = await endpoint.response(to: .init(
            method: "POST", target: "/resolution/check/nonexistent/options", range: nil, body: disableBody
        ))
        XCTAssertEqual(unknownCheck.status, 404)

        // Invalid option value returns 400
        let badBody = try JSONSerialization.data(withJSONObject: ["enabled": "yes"])
        let badRes = await endpoint.response(to: .init(
            method: "POST", target: "/resolution/check/free_space/options", range: nil, body: badBody
        ))
        XCTAssertEqual(badRes.status, 400)

        // Persists across restart
        let reloaded = SupervisorResolutionEndpoint(directory: dir, isHealthy: { false }, freeSpaceBytes: { 10_000_000_000 })
        let reloadedInfo = try decodeData(await reloaded.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        XCTAssertEqual(reloadedInfo["unhealthy"] as? [String], ["supervisor"])
        let reloadedChecks = try XCTUnwrap(reloadedInfo["checks"] as? [[String: Any]])
        let freeSpace = try XCTUnwrap(reloadedChecks.first { $0["slug"] as? String == "free_space" })
        XCTAssertEqual(freeSpace["enabled"] as? Bool, false)
    }

    func testRunCheckAndHealthcheckDetectsLowFreeSpace() async throws {
        let freeBytes = FreeBytesBox(value: 500_000_000) // < 1 GiB
        let endpoint = SupervisorResolutionEndpoint(freeSpaceBytes: { await freeBytes.get() })

        // Healthcheck runs enabled checks and creates free_space issue
        let hcRes = await endpoint.response(to: .init(method: "POST", target: "/resolution/healthcheck", range: nil, body: Data()))
        XCTAssertEqual(hcRes.status, 200)

        let info1 = try decodeData(await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        let issues1 = try XCTUnwrap(info1["issues"] as? [[String: Any]])
        XCTAssertEqual(issues1.count, 1)
        XCTAssertEqual(issues1[0]["type"] as? String, "free_space")
        XCTAssertEqual(issues1[0]["context"] as? String, "system")

        // Free space recovers -> running check clears issue
        await freeBytes.set(5_000_000_000)
        let runRes = await endpoint.response(to: .init(method: "POST", target: "/resolution/check/free_space/run", range: nil, body: Data()))
        XCTAssertEqual(runRes.status, 200)

        let info2 = try decodeData(await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        XCTAssertEqual((info2["issues"] as? [[String: Any]])?.count, 0)
    }

    func testIssuesAndSuggestionsLifecycle() async throws {
        let applied = AppliedSuggestionsBox()
        let endpoint = SupervisorResolutionEndpoint(applySuggestion: { suggestion in
            await applied.record(suggestion.uuid)
        })

        let issue = await endpoint.addIssue(type: "corrupt_repository", context: "store", reference: "repo1")
        let suggestion1 = await endpoint.addSuggestion(type: "execute_reset", context: "store", reference: "repo1", auto: false)
        let suggestion2 = await endpoint.addSuggestion(type: "execute_reload", context: "store", reference: "repo1", auto: true)

        // GET /resolution/issue/{uuid}/suggestions returns both
        let listRes = await endpoint.response(to: .init(
            method: "GET", target: "/resolution/issue/\(issue.uuid)/suggestions", range: nil, body: Data()
        ))
        XCTAssertEqual(listRes.status, 200)
        let listData = try decodeData(listRes)
        let suggestions = try XCTUnwrap(listData["suggestions"] as? [[String: Any]])
        XCTAssertEqual(suggestions.count, 2)

        // DELETE /resolution/suggestion/{uuid} dismisses suggestion2
        let delSug = await endpoint.response(to: .init(
            method: "DELETE", target: "/resolution/suggestion/\(suggestion2.uuid)", range: nil, body: Data()
        ))
        XCTAssertEqual(delSug.status, 200)

        // POST /resolution/suggestion/{uuid} applies suggestion1 and resolves matching issue
        let applySug = await endpoint.response(to: .init(
            method: "POST", target: "/resolution/suggestion/\(suggestion1.uuid)", range: nil, body: Data()
        ))
        XCTAssertEqual(applySug.status, 200)
        let appliedUUIDs = await applied.all()
        XCTAssertEqual(appliedUUIDs, [suggestion1.uuid])

        // Applying again returns 404
        let applyAgain = await endpoint.response(to: .init(
            method: "POST", target: "/resolution/suggestion/\(suggestion1.uuid)", range: nil, body: Data()
        ))
        XCTAssertEqual(applyAgain.status, 404)

        // Dismiss issue directly
        let issue2 = await endpoint.addIssue(type: "dns_server_failed", context: "dnsserver", reference: "1.1.1.1")
        let delIssue = await endpoint.response(to: .init(
            method: "DELETE", target: "/resolution/issue/\(issue2.uuid)", range: nil, body: Data()
        ))
        XCTAssertEqual(delIssue.status, 200)
        let missingIssue = await endpoint.response(to: .init(
            method: "GET", target: "/resolution/issue/\(issue2.uuid)/suggestions", range: nil, body: Data()
        ))
        XCTAssertEqual(missingIssue.status, 404)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("macha-resolution-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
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

private actor FreeBytesBox {
    private var value: Int64
    init(value: Int64) { self.value = value }
    func get() -> Int64 { value }
    func set(_ newValue: Int64) { value = newValue }
}

private actor AppliedSuggestionsBox {
    private var uuids: [String] = []
    func record(_ uuid: String) { uuids.append(uuid) }
    func all() -> [String] { uuids }
}
