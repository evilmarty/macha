import Foundation
import XCTest

@testable import MachaCore

final class SupervisorResolutionEndpointTests: XCTestCase {
    func testResolutionInfoAndCheckOptionsPersistence() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let endpoint = SupervisorResolutionEndpoint(
            directory: dir, isHealthy: { true }, freeSpaceBytes: { 10_000_000_000 })

        let infoRes = await endpoint.response(
            to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data()))
        XCTAssertEqual(infoRes.status, 200)
        let info = try decodeData(infoRes)
        XCTAssertEqual(info["unsupported"] as? [String], [])
        XCTAssertEqual(info["unhealthy"] as? [String], [])
        XCTAssertEqual((info["issues"] as? [[String: Any]])?.count, 0)
        let checks = try XCTUnwrap(info["checks"] as? [[String: Any]])
        XCTAssertEqual(checks.map { $0["slug"] as? String }, ["free_space", "backups", "core_security"])
        XCTAssertTrue(checks.allSatisfy { $0["enabled"] as? Bool == true })

        // Disable free_space check
        let disableBody = try JSONSerialization.data(withJSONObject: ["enabled": false])
        let disableRes = await endpoint.response(
            to: .init(
                method: "POST", target: "/resolution/check/free_space/options", range: nil, body: disableBody
            ))
        XCTAssertEqual(disableRes.status, 200)

        // Unknown check returns 404
        let unknownCheck = await endpoint.response(
            to: .init(
                method: "POST", target: "/resolution/check/nonexistent/options", range: nil, body: disableBody
            ))
        XCTAssertEqual(unknownCheck.status, 404)

        // Invalid option value returns 400
        let badBody = try JSONSerialization.data(withJSONObject: ["enabled": "yes"])
        let badRes = await endpoint.response(
            to: .init(
                method: "POST", target: "/resolution/check/free_space/options", range: nil, body: badBody
            ))
        XCTAssertEqual(badRes.status, 400)

        // Persists across restart
        let reloaded = SupervisorResolutionEndpoint(
            directory: dir, isHealthy: { false }, freeSpaceBytes: { 10_000_000_000 })
        let reloadedInfo = try decodeData(
            await reloaded.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        XCTAssertEqual(reloadedInfo["unhealthy"] as? [String], ["supervisor"])
        let reloadedChecks = try XCTUnwrap(reloadedInfo["checks"] as? [[String: Any]])
        let freeSpace = try XCTUnwrap(reloadedChecks.first { $0["slug"] as? String == "free_space" })
        XCTAssertEqual(freeSpace["enabled"] as? Bool, false)
    }

    func testRunCheckAndHealthcheckDetectsLowFreeSpace() async throws {
        let freeBytes = FreeBytesBox(value: 500_000_000)  // < 1 GiB
        let endpoint = SupervisorResolutionEndpoint(freeSpaceBytes: { await freeBytes.get() })

        // Healthcheck runs enabled checks and creates free_space issue
        let hcRes = await endpoint.response(
            to: .init(method: "POST", target: "/resolution/healthcheck", range: nil, body: Data()))
        XCTAssertEqual(hcRes.status, 200)

        let info1 = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        let issues1 = try XCTUnwrap(info1["issues"] as? [[String: Any]])
        XCTAssertEqual(issues1.count, 1)
        XCTAssertEqual(issues1[0]["type"] as? String, "free_space")
        XCTAssertEqual(issues1[0]["context"] as? String, "system")

        // Free space recovers -> running check clears issue
        await freeBytes.set(5_000_000_000)
        let runRes = await endpoint.response(
            to: .init(method: "POST", target: "/resolution/check/free_space/run", range: nil, body: Data()))
        XCTAssertEqual(runRes.status, 200)

        let info2 = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        XCTAssertEqual((info2["issues"] as? [[String: Any]])?.count, 0)
    }

    func testIssuesAndSuggestionsLifecycle() async throws {
        let applied = AppliedSuggestionsBox()
        let endpoint = SupervisorResolutionEndpoint(applySuggestion: { suggestion in
            await applied.record(suggestion.uuid)
        })

        let issue = await endpoint.addIssue(type: "corrupt_repository", context: "store", reference: "repo1")
        let suggestion1 = await endpoint.addSuggestion(
            type: "execute_reset", context: "store", reference: "repo1", auto: false)
        let suggestion2 = await endpoint.addSuggestion(
            type: "execute_reload", context: "store", reference: "repo1", auto: true)

        // GET /resolution/issue/{uuid}/suggestions returns both
        let listRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/resolution/issue/\(issue.uuid)/suggestions", range: nil, body: Data()
            ))
        XCTAssertEqual(listRes.status, 200)
        let listData = try decodeData(listRes)
        let suggestions = try XCTUnwrap(listData["suggestions"] as? [[String: Any]])
        XCTAssertEqual(suggestions.count, 2)

        // DELETE /resolution/suggestion/{uuid} dismisses suggestion2
        let delSug = await endpoint.response(
            to: .init(
                method: "DELETE", target: "/resolution/suggestion/\(suggestion2.uuid)", range: nil, body: Data()
            ))
        XCTAssertEqual(delSug.status, 200)

        // POST /resolution/suggestion/{uuid} applies suggestion1 and resolves matching issue
        let applySug = await endpoint.response(
            to: .init(
                method: "POST", target: "/resolution/suggestion/\(suggestion1.uuid)", range: nil, body: Data()
            ))
        XCTAssertEqual(applySug.status, 200)
        let appliedUUIDs = await applied.all()
        XCTAssertEqual(appliedUUIDs, [suggestion1.uuid])

        // Applying again returns 404
        let applyAgain = await endpoint.response(
            to: .init(
                method: "POST", target: "/resolution/suggestion/\(suggestion1.uuid)", range: nil, body: Data()
            ))
        XCTAssertEqual(applyAgain.status, 404)

        // Dismiss issue directly
        let issue2 = await endpoint.addIssue(type: "dns_server_failed", context: "dnsserver", reference: "1.1.1.1")
        let delIssue = await endpoint.response(
            to: .init(
                method: "DELETE", target: "/resolution/issue/\(issue2.uuid)", range: nil, body: Data()
            ))
        XCTAssertEqual(delIssue.status, 200)
        let missingIssue = await endpoint.response(
            to: .init(
                method: "GET", target: "/resolution/issue/\(issue2.uuid)/suggestions", range: nil, body: Data()
            ))
        XCTAssertEqual(missingIssue.status, 404)
    }

    func testDockerConfigRestartRequiredIssuesAndExecuteRebuildLifecycle() async throws {
        actor EventCollector {
            var events: [(String, String, String?)] = []
            func record(_ data: Data) {
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let outer = obj["data"] as? [String: Any],
                    let event = outer["event"] as? String,
                    let issue = outer["data"] as? [String: Any],
                    let context = issue["context"] as? String
                else { return }
                let reference = issue["reference"] as? String
                events.append((event, context, reference))
            }
            func all() -> [(String, String, String?)] { events }
        }
        let collector = EventCollector()
        let applied = AppliedSuggestionsBox()
        let endpoint = SupervisorResolutionEndpoint(
            applySuggestion: { suggestion in
                await applied.record(suggestion.type)
            },
            onIssueEvent: { data in
                await collector.record(data)
            }
        )

        await endpoint.markRestartRequired(core: true, appSlugs: ["core_samba"])
        let corePending = await endpoint.isCoreRestartRequired()
        let appSlugs = await endpoint.pendingRestartAppSlugs()
        XCTAssertTrue(corePending)
        XCTAssertEqual(appSlugs, ["core_samba"])

        let info = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        let issues = try XCTUnwrap(info["issues"] as? [[String: Any]])
        XCTAssertEqual(issues.count, 3)
        XCTAssertEqual(Set(issues.compactMap { $0["context"] as? String }), ["system", "core", "addon"])
        let suggestions = try XCTUnwrap(info["suggestions"] as? [[String: Any]])
        XCTAssertEqual(suggestions.count, 1)
        XCTAssertEqual(suggestions[0]["type"] as? String, "execute_rebuild")
        XCTAssertEqual(suggestions[0]["context"] as? String, "system")

        // Clearing Core alone keeps system issue until app also restarts
        await endpoint.clearCoreRestartRequired()
        let coreStillPending = await endpoint.isCoreRestartRequired()
        XCTAssertFalse(coreStillPending)
        let afterCoreInfo = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        XCTAssertEqual((afterCoreInfo["issues"] as? [[String: Any]])?.count, 2)

        // Clearing the app removes the remaining addon and system issues + suggestion
        await endpoint.clearAppRestartRequired(slug: "core_samba")
        let afterAppInfo = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        XCTAssertEqual((afterAppInfo["issues"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((afterAppInfo["suggestions"] as? [[String: Any]])?.count, 0)

        // Re-marking and applying execute_rebuild clears all docker_config issues at once
        await endpoint.markRestartRequired(core: true, appSlugs: ["core_samba"])
        let rebuildInfo = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        let rebuildSuggestion = try XCTUnwrap((rebuildInfo["suggestions"] as? [[String: Any]])?.first)
        let rebuildUUID = try XCTUnwrap(rebuildSuggestion["uuid"] as? String)
        let applyRes = await endpoint.response(
            to: .init(
                method: "POST", target: "/resolution/suggestion/\(rebuildUUID)", range: nil, body: Data()
            ))
        XCTAssertEqual(applyRes.status, 200)
        let appliedTypes = await applied.all()
        XCTAssertEqual(appliedTypes, ["execute_rebuild"])
        let finalInfo = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/resolution/info", range: nil, body: Data())))
        XCTAssertEqual((finalInfo["issues"] as? [[String: Any]])?.count, 0)
        let events = await collector.all()
        XCTAssertTrue(events.contains(where: { $0.0 == "issue_changed" && $0.1 == "system" }))
        XCTAssertTrue(events.contains(where: { $0.0 == "issue_removed" && $0.1 == "system" }))
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-resolution-\(UUID().uuidString)", isDirectory: true)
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
