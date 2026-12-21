import Foundation
import XCTest

@testable import MachaCore

@MainActor
final class SupervisorJobEndpointTests: XCTestCase {
    func testStatusAndEventReportActualJobState() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let job = try await jobs.start(.backup)
        let endpoint = SupervisorJobEndpoint(jobs: jobs)
        let hex = job.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let request = SupervisorHTTPRequest(method: "GET", target: "/jobs/\(hex)", range: nil, body: Data())
        let running = await endpoint.response(to: request)
        XCTAssertEqual(running.status, 200)
        let runningObject = try object(running)
        let runningData = try XCTUnwrap(runningObject["data"] as? [String: Any])
        XCTAssertEqual(runningData["uuid"] as? String, hex)
        XCTAssertEqual(runningData["done"] as? Bool, false)
        XCTAssertTrue(runningData["reference"] is NSNull)
        let infoRequest = SupervisorHTTPRequest(method: "GET", target: "/jobs/info", range: nil, body: Data())
        let info = await endpoint.info(to: infoRequest)
        let infoData = try XCTUnwrap(try object(info)["data"] as? [String: Any])
        let active = try XCTUnwrap(infoData["jobs"] as? [[String: Any]])
        XCTAssertEqual(active.first?["uuid"] as? String, hex)

        let completed = try await jobs.succeed(job.id, reference: "abcd1234")
        let response = await endpoint.response(to: request)
        let data = try XCTUnwrap(try object(response)["data"] as? [String: Any])
        XCTAssertEqual(data["reference"] as? String, "abcd1234")
        XCTAssertEqual(data["done"] as? Bool, true)
        XCTAssertEqual((data["errors"] as? [Any])?.count, 0)
        let completedInfo = await endpoint.info(to: infoRequest)
        let completedInfoData = try XCTUnwrap(try object(completedInfo)["data"] as? [String: Any])
        XCTAssertTrue((completedInfoData["jobs"] as? [Any])?.isEmpty == true)
        let event = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: SupervisorJobEndpoint.event(for: completed)) as? [String: Any])
        let outer = try XCTUnwrap(event["data"] as? [String: Any])
        XCTAssertEqual(outer["event"] as? String, "job")
        let eventData = try XCTUnwrap(outer["data"] as? [String: Any])
        XCTAssertEqual(eventData["uuid"] as? String, hex)
        XCTAssertEqual(eventData["reference"] as? String, "abcd1234")
    }

    func testRejectsMalformedIdentifiersAndUnknownJobs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: directory))
        for path in [
            "/jobs/../x", "/jobs/123456789012345678901234567890ab?x=1",
            "/jobs/123456789012345678901234567890AB",
            "/jobs/123456789012345678901234567890ab",
        ] {
            let response = await endpoint.response(
                to: SupervisorHTTPRequest(
                    method: "GET", target: path, range: nil, body: Data()
                ))
            XCTAssertEqual(response.status, 404)
        }
    }

    func testExposesAllJobKindsAndKeepsRestoreRunningUntilFinalized() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let endpoint = SupervisorJobEndpoint(jobs: jobs)
        let infoRequest = SupervisorHTTPRequest(method: "GET", target: "/jobs/info", range: nil, body: Data())
        for kind in [SupervisorJob.Kind.importBackup, .deleteBackup] {
            let job = try await jobs.start(kind)
            let runningInfo = await endpoint.info(to: infoRequest)
            let runningJobs = try XCTUnwrap(
                (try object(runningInfo)["data"] as? [String: Any])?["jobs"] as? [[String: Any]])
            XCTAssertEqual(runningJobs.first?["uuid"] as? String, job.hexID)
            XCTAssertEqual(runningJobs.first?["done"] as? Bool, false)

            let lookupRequest = SupervisorHTTPRequest(
                method: "GET", target: "/jobs/\(job.hexID)", range: nil, body: Data())
            let runningLookup = await endpoint.response(to: lookupRequest)
            XCTAssertEqual(runningLookup.status, 200)
            let runningData = try XCTUnwrap(try object(runningLookup)["data"] as? [String: Any])
            XCTAssertEqual(runningData["uuid"] as? String, job.hexID)
            XCTAssertEqual(runningData["done"] as? Bool, false)

            _ = try await jobs.succeed(job.id, reference: "abcd1234")
            let completedLookup = await endpoint.response(to: lookupRequest)
            XCTAssertEqual(completedLookup.status, 200)
            let completedData = try XCTUnwrap(try object(completedLookup)["data"] as? [String: Any])
            XCTAssertEqual(completedData["done"] as? Bool, true)
            XCTAssertEqual(completedData["reference"] as? String, "abcd1234")
        }
        let restore = try await jobs.start(.restore)
        _ = try await jobs.succeedRestoreForFinalization(restore.id)
        let heldResponse = await endpoint.info(to: infoRequest)
        let held = try XCTUnwrap(try object(heldResponse)["data"] as? [String: Any])
        let visible = try XCTUnwrap((held["jobs"] as? [[String: Any]])?.first)
        XCTAssertEqual(visible["done"] as? Bool, false)
        XCTAssertEqual(visible["uuid"] as? String, restore.hexID)
        try await jobs.completeRestoreFinalization(restore.id)
        let finishedResponse = await endpoint.info(to: infoRequest)
        let finished = try XCTUnwrap(try object(finishedResponse)["data"] as? [String: Any])
        XCTAssertTrue((finished["jobs"] as? [Any])?.isEmpty == true)
    }

    func testJobOptionsPersistenceAndReset() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            let jobs = try SupervisorJobs(directory: directory)
            let endpoint = SupervisorJobEndpoint(jobs: jobs)

            // Reject invalid condition
            let invalid = await endpoint.options(
                to: .init(
                    method: "POST", target: "/jobs/options", range: nil,
                    body: Data(#"{"ignore_conditions":["not_a_condition"]}"#.utf8)
                ))
            XCTAssertEqual(invalid.status, 400)

            // Reject unknown key
            let unknownKey = await endpoint.options(
                to: .init(
                    method: "POST", target: "/jobs/options", range: nil,
                    body: Data(#"{"unknown":true}"#.utf8)
                ))
            XCTAssertEqual(unknownKey.status, 400)

            // Set valid conditions (with duplicate deduplicated)
            let updated = await endpoint.options(
                to: .init(
                    method: "POST", target: "/jobs/options", range: nil,
                    body: Data(#"{"ignore_conditions":["healthy","free_space","healthy"]}"#.utf8)
                ))
            XCTAssertEqual(updated.status, 200)

            let info = await endpoint.info(to: .init(method: "GET", target: "/jobs/info", range: nil, body: Data()))
            let data = try XCTUnwrap(try object(info)["data"] as? [String: Any])
            XCTAssertEqual(data["ignore_conditions"] as? [String], ["healthy", "free_space"])
        }

        // Reopen and verify persistence, then reset
        let reopened = try SupervisorJobs(directory: directory)
        let endpoint = SupervisorJobEndpoint(jobs: reopened)
        let infoAfterReopen = await endpoint.info(
            to: .init(method: "GET", target: "/jobs/info", range: nil, body: Data()))
        let dataAfterReopen = try XCTUnwrap(try object(infoAfterReopen)["data"] as? [String: Any])
        XCTAssertEqual(dataAfterReopen["ignore_conditions"] as? [String], ["healthy", "free_space"])

        let reset = await endpoint.reset(to: .init(method: "POST", target: "/jobs/reset", range: nil, body: Data()))
        XCTAssertEqual(reset.status, 200)

        let infoAfterReset = await endpoint.info(
            to: .init(method: "GET", target: "/jobs/info", range: nil, body: Data()))
        let dataAfterReset = try XCTUnwrap(try object(infoAfterReset)["data"] as? [String: Any])
        XCTAssertEqual(dataAfterReset["ignore_conditions"] as? [String], [])
    }

    func testDeleteJobRemovesCompletedAndRejectsRunningAndRoutesV2() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [jobsDir, logsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: dir) }

        let jobs = try SupervisorJobs(directory: jobsDir)
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: try SupervisorLog(directory: logsDir)),
            jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: try SupervisorBackupStorage(directory: backupsDir))
        )

        // Running job cannot be deleted
        let running = try await jobs.start(.backup)
        let deleteRunning = await router.response(
            to: .init(
                method: "DELETE", target: "/jobs/\(running.hexID)", range: nil, body: Data()
            ))
        XCTAssertEqual(deleteRunning.status, 400)

        // Completed job can be deleted (and disappears on GET)
        _ = try await jobs.succeed(running.id, reference: "abcd1234")
        let deleteCompleted = await router.response(
            to: .init(
                method: "DELETE", target: "/v2/jobs/\(running.hexID)", range: nil, body: Data()
            ))
        XCTAssertEqual(deleteCompleted.status, 200)

        let fetchDeleted = await router.response(
            to: .init(
                method: "GET", target: "/jobs/\(running.hexID)", range: nil, body: Data()
            ))
        XCTAssertEqual(fetchDeleted.status, 404)

        // Deleting unknown job returns 404
        let deleteMissing = await router.response(
            to: .init(
                method: "DELETE", target: "/jobs/\(running.hexID)", range: nil, body: Data()
            ))
        XCTAssertEqual(deleteMissing.status, 404)

        // Restore held for finalization cannot be deleted
        let restore = try await jobs.start(.restore)
        _ = try await jobs.succeedRestoreForFinalization(restore.id)
        let deleteHeld = await router.response(
            to: .init(
                method: "DELETE", target: "/jobs/\(restore.hexID)", range: nil, body: Data()
            ))
        XCTAssertEqual(deleteHeld.status, 400)
        try await jobs.completeRestoreFinalization(restore.id)
        let deleteFinalized = await router.response(
            to: .init(
                method: "DELETE", target: "/jobs/\(restore.hexID)", range: nil, body: Data()
            ))
        XCTAssertEqual(deleteFinalized.status, 200)

        // V2 options and reset routes
        let v2Options = await router.response(
            to: .init(
                method: "POST", target: "/v2/jobs/options", range: nil,
                body: Data(#"{"ignore_conditions":["healthy"]}"#.utf8)
            ))
        XCTAssertEqual(v2Options.status, 200)
        let v2Reset = await router.response(
            to: .init(
                method: "POST", target: "/v2/jobs/reset", range: nil, body: Data()
            ))
        XCTAssertEqual(v2Reset.status, 200)
    }

    func testCoreUpdateJobLifecycleAndSerialization() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let jobs = try SupervisorJobs(directory: dir)
        let endpoint = SupervisorJobEndpoint(jobs: jobs)
        let job = try await jobs.start(.coreUpdate)
        try await jobs.authorizeCoreUpdateLifecycle(job.id)

        do {
            _ = try await jobs.start(.backup)
            XCTFail("Expected busy error while coreUpdate is running")
        } catch SupervisorJobError.busy {}

        let runningRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/jobs/\(job.hexID)", range: nil, body: Data()
            ))
        let runningData = try XCTUnwrap(try object(runningRes)["data"] as? [String: Any])
        XCTAssertEqual(runningData["name"] as? String, "core_update")
        XCTAssertEqual(runningData["done"] as? Bool, false)
        XCTAssertEqual(runningData["progress"] as? Int, 0)
        XCTAssertTrue(runningData["stage"] is NSNull)

        _ = await jobs.updateProgress(job.id, progress: 45, stage: "downloading")
        let progressRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/jobs/\(job.hexID)", range: nil, body: Data()
            ))
        let progressData = try XCTUnwrap(try object(progressRes)["data"] as? [String: Any])
        XCTAssertEqual(progressData["progress"] as? Int, 45)
        XCTAssertEqual(progressData["stage"] as? String, "downloading")

        _ = try await jobs.succeed(job.id, reference: "2026.12.4")
        let doneRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/jobs/\(job.hexID)", range: nil, body: Data()
            ))
        let doneData = try XCTUnwrap(try object(doneRes)["data"] as? [String: Any])
        XCTAssertEqual(doneData["name"] as? String, "core_update")
        XCTAssertEqual(doneData["done"] as? Bool, true)
        XCTAssertEqual(doneData["progress"] as? Int, 100)
        XCTAssertTrue(doneData["stage"] is NSNull)
        XCTAssertEqual(doneData["reference"] as? String, "2026.12.4")
    }

    private func object(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let data) = response.body else { throw CocoaError(.fileReadCorruptFile) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
