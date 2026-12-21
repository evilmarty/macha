import Foundation
import XCTest

@testable import MachaCore

final class SupervisorCoreControlEndpointTests: XCTestCase {
    private actor Recorder {
        var starts = 0
        var stops = 0
        var rebuildSafeModes: [Bool] = []
        var updates: [(String?, Bool)] = []
        func recordStart() { starts += 1 }
        func recordStop() { stops += 1 }
        func recordRebuild(_ safeMode: Bool) { rebuildSafeModes.append(safeMode) }
        func recordUpdate(_ version: String?, _ backup: Bool) { updates.append((version, backup)) }
    }

    func testCoreLifecycleEndpoints() async throws {
        let recorder = Recorder()
        let control = SupervisorCoreControlEndpoint(
            start: { await recorder.recordStart() },
            stop: { await recorder.recordStop() },
            rebuild: { safeMode in await recorder.recordRebuild(safeMode) },
            update: { version, backup in await recorder.recordUpdate(version, backup) }
        )

        let startRes = await control.response(to: request("/core/start", method: "POST"))
        XCTAssertEqual(startRes.status, 200)
        let startCount = await recorder.starts
        XCTAssertEqual(startCount, 1)

        let stopRes = await control.response(to: request("/core/stop", method: "POST", body: #"{"force":true}"#))
        XCTAssertEqual(stopRes.status, 200)
        let stopCount = await recorder.stops
        XCTAssertEqual(stopCount, 1)

        let rebuildRes = await control.response(
            to: request("/core/rebuild", method: "POST", body: #"{"safe_mode":true}"#))
        XCTAssertEqual(rebuildRes.status, 200)
        let rebuilds = await recorder.rebuildSafeModes
        XCTAssertEqual(rebuilds, [true])

        let updateRes = await control.response(
            to: request(
                "/core/update", method: "POST", body: #"{"version":"2026.12.3","backup":true}"#
            ))
        XCTAssertEqual(updateRes.status, 200)
        let updates = await recorder.updates
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates[0].0, "2026.12.3")
        XCTAssertEqual(updates[0].1, true)

        let defaultUpdateControl = SupervisorCoreControlEndpoint(
            start: {}, stop: {}, rebuild: { _ in }
        )
        let unsupportedUpdate = await defaultUpdateControl.response(to: request("/core/update", method: "POST"))
        XCTAssertEqual(unsupportedUpdate.status, 400)
    }

    func testCoreStopAndRebuildRespectOfflineDatabaseMigration() async throws {
        let migratingState: SupervisorHTTPTransport.Handler = { _ in
            SupervisorHTTPResponse(
                status: 200, contentType: "application/json",
                body: Data(#"{"recorder_state":{"migration_in_progress":true,"migration_is_live":false}}"#.utf8)
            )
        }
        let control = SupervisorCoreControlEndpoint(
            checkState: migratingState,
            start: { throw SupervisorCoreControlError.alreadyRunning },
            stop: {},
            rebuild: { _ in }
        )

        let alreadyRunning = await control.response(to: request("/core/start", method: "POST"))
        XCTAssertEqual(alreadyRunning.status, 400)

        let blockedStop = await control.response(to: request("/core/stop", method: "POST"))
        XCTAssertEqual(blockedStop.status, 400)
        let forcedStop = await control.response(to: request("/core/stop", method: "POST", body: #"{"force":true}"#))
        XCTAssertEqual(forcedStop.status, 200)

        let blockedRebuild = await control.response(to: request("/core/rebuild", method: "POST"))
        XCTAssertEqual(blockedRebuild.status, 400)
        let forcedRebuild = await control.response(
            to: request("/core/rebuild", method: "POST", body: #"{"force":true}"#))
        XCTAssertEqual(forcedRebuild.status, 200)
    }

    func testCoreStatsSocketsAndLogsThroughRouter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macha-core-ctrl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let supervisorLog = try SupervisorLog(directory: root.appendingPathComponent("logs"))
        let coreStore = try LogStore(
            directory: root.appendingPathComponent("core-logs"),
            output: { _ in }, fileOutput: { _ in }, fileError: { _ in },
            followFile: false, kind: .core)
        let coreLog = try SupervisorLog(store: coreStore)
        try coreLog.write(Data("\u{001B}[32mCore started\u{001B}[0m\nSecond line\n".utf8))

        let jobsDir = root.appendingPathComponent("jobs")
        let backupsDir = root.appendingPathComponent("backups")
        try FileManager.default.createDirectory(
            at: jobsDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: backupsDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: backupsDir)
        let sampleStats = SupervisorAppStats(
            cpuPercent: 18.5, cpuUsage: 123_000, cpuSystemUsage: 45_000, onlineCPUs: 4,
            memoryUsage: 256_000_000, memoryLimit: 1_073_741_824, memoryPercent: 23.84,
            networkRx: 1000, networkTx: 2000, blkRead: 4096, blkWrite: 8192
        )
        let control = SupervisorCoreControlEndpoint(
            start: {}, stop: {}, rebuild: { _ in },
            stats: { sampleStats },
            sockets: { [CoreSocketInfo(path: "/tmp/core.sock", type: "unix")] }
        )
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: supervisorLog),
            jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage),
            coreControl: control,
            coreLogs: SupervisorLogEndpoint(log: coreLog, bootID: { "boot-core-1" })
        )

        // V1 stats & legacy /homeassistant/stats alias
        let v1Stats = await router.response(to: request("/core/stats"))
        XCTAssertEqual(v1Stats.status, 200)
        let v1Data = try decodeData(v1Stats)
        XCTAssertEqual(v1Data["cpu_percent"] as? Double, 18.5)
        XCTAssertNil(v1Data["cpu_usage"])

        let legacyStats = await router.response(to: request("/homeassistant/stats"))
        XCTAssertEqual(legacyStats.status, 200)

        // V2 stats & V1-only legacy route rejected on /v2
        let v2Stats = await router.response(to: request("/v2/core/stats"))
        XCTAssertEqual(v2Stats.status, 200)
        let v2Data = try decodeData(v2Stats)
        XCTAssertNil(v2Data["cpu_percent"])
        XCTAssertEqual(v2Data["cpu_usage"] as? Int, 123_000)
        XCTAssertEqual(v2Data["online_cpus"] as? Int, 4)

        let v2Legacy = await router.response(to: request("/v2/homeassistant/stats"))
        XCTAssertEqual(v2Legacy.status, 404)

        // Sockets
        let socketsRes = await router.response(to: request("/core/sockets"))
        XCTAssertEqual(socketsRes.status, 200)
        let socketsData = try decodeData(socketsRes)
        let sockets = try XCTUnwrap(socketsData["sockets"] as? [[String: Any]])
        XCTAssertEqual(sockets.count, 1)
        XCTAssertEqual(sockets[0]["path"] as? String, "/tmp/core.sock")
        XCTAssertEqual(sockets[0]["type"] as? String, "unix")

        // Core logs: snapshot, no_colors, Accept negotiation, boots, V1 alias, V2
        let logsRes = await router.response(to: request("/core/logs?no_colors=true", accept: "text/x-log"))
        XCTAssertEqual(logsRes.status, 200)
        XCTAssertEqual(logsRes.contentType, "text/x-log")
        guard case .data(let logBody) = logsRes.body else { return XCTFail("Expected log data") }
        XCTAssertEqual(String(decoding: logBody, as: UTF8.self), "Core started\nSecond line\n")

        let bootLogsRes = await router.response(to: request("/core/logs/boots/boot-core-1/latest"))
        XCTAssertEqual(bootLogsRes.status, 200)

        let v2LogsRes = await router.response(to: request("/v2/core/logs/latest"))
        XCTAssertEqual(v2LogsRes.status, 200)

        let legacyLogsRes = await router.response(to: request("/homeassistant/logs"))
        XCTAssertEqual(legacyLogsRes.status, 200)

        let followRes = await router.response(to: request("/core/logs/follow"))
        XCTAssertEqual(followRes.status, 200)
        guard case .stream = followRes.body else { return XCTFail("Expected log stream") }
    }

    func testCoreUpdateValidationMigrationGuardAndTargetResolution() async throws {
        actor Recorder {
            var calls: [(String?, Bool)] = []
            var nextError: Error?
            func setError(_ error: Error?) { nextError = error }
            func record(version: String?, backup: Bool) throws {
                calls.append((version, backup))
                if let nextError { throw nextError }
            }
            func allCalls() -> [(String?, Bool)] { calls }
        }

        let recorder = Recorder()
        let migrationInProgress: SupervisorHTTPTransport.Handler = { _ in
            SupervisorHTTPResponse(
                status: 200, contentType: "application/json",
                body: Data(#"{"recorder_state":{"migration_in_progress":true,"migration_is_live":false}}"#.utf8)
            )
        }
        let migrationDone: SupervisorHTTPTransport.Handler = { _ in
            SupervisorHTTPResponse(
                status: 200, contentType: "application/json",
                body: Data(#"{"recorder_state":{"migration_in_progress":false,"migration_is_live":false}}"#.utf8)
            )
        }

        let blockedEndpoint = SupervisorCoreControlEndpoint(
            checkState: migrationInProgress,
            start: {}, stop: {}, rebuild: { _ in },
            update: { version, backup in try await recorder.record(version: version, backup: backup) }
        )
        let blocked = await blockedEndpoint.response(
            to: request(
                "/core/update", method: "POST", body: #"{"version":"2026.12.4","backup":true}"#
            ))
        XCTAssertEqual(blocked.status, 400)
        let callsAfterBlocked = await recorder.allCalls()
        XCTAssertTrue(callsAfterBlocked.isEmpty)

        let endpoint = SupervisorCoreControlEndpoint(
            checkState: migrationDone,
            start: {}, stop: {}, rebuild: { _ in },
            update: { version, backup in try await recorder.record(version: version, backup: backup) }
        )
        let ok = await endpoint.response(
            to: request(
                "/core/update", method: "POST", body: #"{"version":"2026.12.4","backup":true}"#
            ))
        XCTAssertEqual(ok.status, 200)
        let okDefault = await endpoint.response(to: request("/core/update", method: "POST"))
        XCTAssertEqual(okDefault.status, 200)

        let recorded = await recorder.allCalls()
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded[0].0, "2026.12.4")
        XCTAssertEqual(recorded[0].1, true)
        XCTAssertNil(recorded[1].0)
        XCTAssertEqual(recorded[1].1, false)

        await recorder.setError(SupervisorCoreControlError.unsupported("Already up to date"))
        let unsupported = await endpoint.response(to: request("/core/update", method: "POST"))
        XCTAssertEqual(unsupported.status, 400)

        await recorder.setError(SupervisorJobError.busy)
        let busy = await endpoint.response(to: request("/core/update", method: "POST"))
        XCTAssertEqual(busy.status, 409)

        // Target version resolution
        XCTAssertEqual(
            try MachaRuntime.resolveCoreUpdateTarget(
                requestedVersion: nil, installedVersion: "2026.12.0", latestVersion: "2026.12.4"
            ),
            "2026.12.4"
        )
        XCTAssertEqual(
            try MachaRuntime.resolveCoreUpdateTarget(
                requestedVersion: "2026.12.3", installedVersion: "2026.12.0", latestVersion: "2026.12.4"
            ),
            "2026.12.3"
        )
        XCTAssertThrowsError(
            try MachaRuntime.resolveCoreUpdateTarget(
                requestedVersion: "2026.11.9", installedVersion: "2026.12.0", latestVersion: "2026.12.4"
            ))
        XCTAssertThrowsError(
            try MachaRuntime.resolveCoreUpdateTarget(
                requestedVersion: "2026.12.0", installedVersion: "2026.12.0", latestVersion: "2026.12.4"
            ))
        XCTAssertThrowsError(
            try MachaRuntime.resolveCoreUpdateTarget(
                requestedVersion: nil, installedVersion: "2026.12.0", latestVersion: nil
            ))
    }

    private func request(
        _ target: String, method: String = "GET", body: String = "",
        accept: String? = nil
    ) -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(
            method: method, target: target, range: nil,
            body: Data(body.utf8), accept: accept)
    }

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected streaming response")
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        return try XCTUnwrap(object["data"] as? [String: Any])
    }
}
