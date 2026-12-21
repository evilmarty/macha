import Foundation
import XCTest

@testable import MachaCore

final class SupervisorTimeEndpointTests: XCTestCase {
    func testTimeInfoReturnsFormattedTimestampsAndSyncStatus() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1_766_127_892.5)  // 2025-12-19T07:04:52.500Z
        let status = SupervisorStatusEndpoint(
            timezone: "Australia/Sydney", now: { fixedDate }, readFacts: { Self.facts })
        let endpoint = SupervisorTimeEndpoint(status: status, now: { fixedDate })

        let response = await endpoint.response(to: .init(method: "GET", target: "/time/info", range: nil, body: Data()))
        XCTAssertEqual(response.status, 200)
        let data = try decodeData(response)
        XCTAssertEqual(data["timezone"] as? String, "Australia/Sydney")
        XCTAssertEqual(data["dt_utc"] as? String, "2025-12-19T07:04:52.500Z")
        XCTAssertEqual(data["dt_local"] as? String, "2025-12-19T18:04:52.500+11:00")
        XCTAssertEqual(data["use_ntp"] as? Bool, true)
        XCTAssertEqual(data["dt_synchronized"] as? Bool, true)
    }

    func testTimeOptionsUpdatesAndPersistsTimezoneAcrossStatusAndTime() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macha-time-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)

        let fixedDate = Date(timeIntervalSince1970: 1_766_127_892.0)  // 2025-12-19T07:04:52.000Z
        let status = try SupervisorStatusEndpoint(
            timezone: "UTC", directory: directory, now: { fixedDate }, readFacts: { Self.facts })
        let endpoint = SupervisorTimeEndpoint(status: status, now: { fixedDate })

        // Update timezone (with matching use_ntp no-op)
        let updateBody = try JSONSerialization.data(withJSONObject: ["timezone": "America/New_York", "use_ntp": true])
        let updateRes = await endpoint.response(
            to: .init(method: "POST", target: "/time/options", range: nil, body: updateBody))
        XCTAssertEqual(updateRes.status, 200)

        let timeInfo = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/time/info", range: nil, body: Data())))
        XCTAssertEqual(timeInfo["timezone"] as? String, "America/New_York")
        XCTAssertEqual(timeInfo["dt_local"] as? String, "2025-12-19T02:04:52.000-05:00")

        // Synchronized with /supervisor/info and /host/info
        let hostInfo = try decodeData(
            await status.response(to: .init(method: "GET", target: "/host/info", range: nil, body: Data())))
        XCTAssertEqual(hostInfo["timezone"] as? String, "America/New_York")

        // Persists across restart
        let reloadedStatus = try SupervisorStatusEndpoint(
            timezone: "UTC", directory: directory, now: { fixedDate }, readFacts: { Self.facts })
        let reloadedTime = SupervisorTimeEndpoint(status: reloadedStatus, now: { fixedDate })
        let reloadedInfo = try decodeData(
            await reloadedTime.response(to: .init(method: "GET", target: "/time/info", range: nil, body: Data())))
        XCTAssertEqual(reloadedInfo["timezone"] as? String, "America/New_York")
    }

    func testTimeOptionsValidationAndMethodChecks() async throws {
        let status = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let endpoint = SupervisorTimeEndpoint(status: status)

        // Invalid timezone
        let badTZ = try JSONSerialization.data(withJSONObject: ["timezone": "Mars/Olympus_Mons"])
        let badTZRes = await endpoint.response(
            to: .init(method: "POST", target: "/time/options", range: nil, body: badTZ))
        XCTAssertEqual(badTZRes.status, 400)

        // Mutating use_ntp rejected
        let disableNTP = try JSONSerialization.data(withJSONObject: ["use_ntp": false])
        let disableNTPRes = await endpoint.response(
            to: .init(method: "POST", target: "/time/options", range: nil, body: disableNTP))
        XCTAssertEqual(disableNTPRes.status, 400)

        // Non-boolean use_ntp rejected
        let nonBoolNTP = try JSONSerialization.data(withJSONObject: ["use_ntp": 1])
        let nonBoolNTPRes = await endpoint.response(
            to: .init(method: "POST", target: "/time/options", range: nil, body: nonBoolNTP))
        XCTAssertEqual(nonBoolNTPRes.status, 400)

        // Unknown key rejected
        let unknownKey = try JSONSerialization.data(withJSONObject: ["ntp_server": "pool.ntp.org"])
        let unknownKeyRes = await endpoint.response(
            to: .init(method: "POST", target: "/time/options", range: nil, body: unknownKey))
        XCTAssertEqual(unknownKeyRes.status, 400)

        // Method checks & 404
        let postInfo = await endpoint.response(
            to: .init(method: "POST", target: "/time/info", range: nil, body: Data()))
        XCTAssertEqual(postInfo.status, 405)
        let getOptions = await endpoint.response(
            to: .init(method: "GET", target: "/time/options", range: nil, body: Data()))
        XCTAssertEqual(getOptions.status, 405)
        let unknownPath = await endpoint.response(
            to: .init(method: "GET", target: "/time/unknown", range: nil, body: Data()))
        XCTAssertEqual(unknownPath.status, 404)
    }

    func testRouterDispatchesTimeRoutes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-time-router-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        let logsDir = directory.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = directory.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = directory.appendingPathComponent("backups", isDirectory: true)
        for sub in [logsDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let log = try SupervisorLog(directory: logsDir)
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: backupsDir)
        let status = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let time = SupervisorTimeEndpoint(status: status)
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: log),
            jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage),
            status: status,
            time: time
        )

        let infoRes = await router.response(to: .init(method: "GET", target: "/time/info", range: nil, body: Data()))
        XCTAssertEqual(infoRes.status, 200)
        let data = try decodeData(infoRes)
        XCTAssertEqual(data["timezone"] as? String, "UTC")

        let updateBody = try JSONSerialization.data(withJSONObject: ["timezone": "Europe/London"])
        let updateRes = await router.response(
            to: .init(method: "POST", target: "/time/options", range: nil, body: updateBody))
        XCTAssertEqual(updateRes.status, 200)
        let updated = try decodeData(
            await router.response(to: .init(method: "GET", target: "/time/info", range: nil, body: Data())))
        XCTAssertEqual(updated["timezone"] as? String, "Europe/London")
    }

    private static let facts = SupervisorStatusEndpoint.Facts(
        supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2",
        image: "example/core", guestAddress: "192.0.2.2", gateway: "192.0.2.1",
        subnet: "192.0.2.0/24", hostname: "test-host", operatingSystem: "macOS",
        architecture: "aarch64", port: 9999, ssl: false, diskFree: 1, diskTotal: 3,
        diskUsed: 2, healthy: true, internetAvailable: false
    )

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected response body")
        }
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(obj["result"] as? String, "ok")
        return try XCTUnwrap(obj["data"] as? [String: Any])
    }
}
