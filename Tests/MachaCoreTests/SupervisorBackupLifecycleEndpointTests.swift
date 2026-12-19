import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorBackupLifecycleEndpointTests: XCTestCase {
    func testOptionsPersistsDaysUntilStaleAndUpdatesBackupsInfo() async throws {
        let root = try makePrivateDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storageDir = root.appendingPathComponent("backups", isDirectory: true)
        let jobsDir = root.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        do {
            let storage = try SupervisorBackupStorage(directory: storageDir)
            let jobs = try SupervisorJobs(directory: jobsDir)
            let freeze = SupervisorBackupFreezeController(jobs: jobs, freezeCore: {}, thawCore: {})
            let lifecycle = SupervisorBackupLifecycleEndpoint(storage: storage, freeze: freeze)
            let listing = SupervisorBackupListingEndpoint(storage: storage)

            let initial = await listing.response(to: request(method: "GET", target: "/backups/info"))
            XCTAssertEqual(initial.status, 200)
            XCTAssertEqual((try object(initial)["data"] as? [String: Any])?["days_until_stale"] as? Int, 30)

            let update = await lifecycle.response(to: request(
                method: "POST", target: "/backups/options",
                body: Data(#"{"days_until_stale":14}"#.utf8)
            ))
            XCTAssertEqual(update.status, 200)

            let updated = await listing.response(to: request(method: "GET", target: "/backups/info"))
            XCTAssertEqual(updated.status, 200)
            XCTAssertEqual((try object(updated)["data"] as? [String: Any])?["days_until_stale"] as? Int, 14)

            // Reject invalid and unknown options.
            for badBody in [
                #"{"days_until_stale":0}"#,
                #"{"days_until_stale":-5}"#,
                #"{"days_until_stale":1.5}"#,
                #"{"days_until_stale":true}"#,
                #"{"days_until_stale":"14"}"#,
                #"{"unknown":1}"#,
                ""
            ] {
                let response = await lifecycle.response(to: request(
                    method: "POST", target: "/backups/options", body: Data(badBody.utf8)
                ))
                XCTAssertEqual(response.status, 400, "Expected 400 for body: \(badBody)")
            }
        }

        // Verify persistence across reopen.
        let reopened = try SupervisorBackupStorage(directory: storageDir)
        let days = await reopened.daysUntilStale()
        XCTAssertEqual(days, 14)
    }

    func testReloadValidatesStorageAndRejectsInvalidBodies() async throws {
        let root = try makePrivateDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storageDir = root.appendingPathComponent("backups", isDirectory: true)
        let jobsDir = root.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        let storage = try SupervisorBackupStorage(directory: storageDir)
        let jobs = try SupervisorJobs(directory: jobsDir)
        let freeze = SupervisorBackupFreezeController(jobs: jobs, freezeCore: {}, thawCore: {})
        let lifecycle = SupervisorBackupLifecycleEndpoint(storage: storage, freeze: freeze)

        let emptyBody = await lifecycle.response(to: request(method: "POST", target: "/backups/reload"))
        XCTAssertEqual(emptyBody.status, 200)

        let emptyObject = await lifecycle.response(to: request(
            method: "POST", target: "/backups/reload", body: Data("{}".utf8)
        ))
        XCTAssertEqual(emptyObject.status, 200)

        let badBody = await lifecycle.response(to: request(
            method: "POST", target: "/backups/reload", body: Data(#"{"extra":true}"#.utf8)
        ))
        XCTAssertEqual(badBody.status, 400)
    }

    func testFreezeAndThawLifecycleAndConflicts() async throws {
        let root = try makePrivateDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storageDir = root.appendingPathComponent("backups", isDirectory: true)
        let jobsDir = root.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        let storage = try SupervisorBackupStorage(directory: storageDir)
        let jobs = try SupervisorJobs(directory: jobsDir)
        let hooks = HookCounter()
        let freeze = SupervisorBackupFreezeController(
            jobs: jobs,
            freezeCore: { await hooks.recordFreeze() },
            thawCore: { await hooks.recordThaw() }
        )
        let lifecycle = SupervisorBackupLifecycleEndpoint(storage: storage, freeze: freeze)

        // Thaw before freeze returns 400.
        let earlyThaw = await lifecycle.response(to: request(method: "POST", target: "/backups/thaw"))
        XCTAssertEqual(earlyThaw.status, 400)

        // Invalid timeout returns 400.
        let badTimeout = await lifecycle.response(to: request(
            method: "POST", target: "/backups/freeze", body: Data(#"{"timeout":0}"#.utf8)
        ))
        XCTAssertEqual(badTimeout.status, 400)

        // Freeze succeeds and blocks concurrent freeze and backup jobs.
        let frozen = await lifecycle.response(to: request(
            method: "POST", target: "/backups/freeze", body: Data(#"{"timeout":60}"#.utf8)
        ))
        XCTAssertEqual(frozen.status, 200)
        let freezeCountAfterFreeze = await hooks.freezeCount
        XCTAssertEqual(freezeCountAfterFreeze, 1)

        let secondFreeze = await lifecycle.response(to: request(method: "POST", target: "/backups/freeze"))
        XCTAssertEqual(secondFreeze.status, 409)

        do {
            _ = try await jobs.start(.backup)
            XCTFail("Expected backup job to be blocked while frozen")
        } catch SupervisorJobError.busy {}

        // Thaw succeeds and unblocks subsequent jobs.
        let thawed = await lifecycle.response(to: request(method: "POST", target: "/backups/thaw"))
        XCTAssertEqual(thawed.status, 200)
        let thawCountAfterThaw = await hooks.thawCount
        XCTAssertEqual(thawCountAfterThaw, 1)

        let job = try await jobs.start(.backup)
        // Freeze while a job is running returns 409.
        let busyFreeze = await lifecycle.response(to: request(method: "POST", target: "/backups/freeze"))
        XCTAssertEqual(busyFreeze.status, 409)
        _ = try await jobs.succeed(job.id, reference: "abcd1234")
    }

    func testFreezeFailureReleasesLifecyclePermit() async throws {
        let root = try makePrivateDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let jobsDir = root.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        let jobs = try SupervisorJobs(directory: jobsDir)
        let freeze = SupervisorBackupFreezeController(
            jobs: jobs,
            freezeCore: { throw POSIXError(.EIO) },
            thawCore: {}
        )

        do {
            try await freeze.freeze(timeout: 10)
            XCTFail("Expected freeze to fail")
        } catch {}

        let isFrozen = await freeze.isFrozen()
        XCTAssertFalse(isFrozen)
        let job = try await jobs.start(.backup)
        _ = try await jobs.succeed(job.id, reference: "abcd1234")
    }

    func testFreezeTimeoutAutomaticallyThaws() async throws {
        let root = try makePrivateDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let jobsDir = root.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        let jobs = try SupervisorJobs(directory: jobsDir)
        let hooks = HookCounter()
        let freeze = SupervisorBackupFreezeController(
            jobs: jobs,
            freezeCore: { await hooks.recordFreeze() },
            thawCore: { await hooks.recordThaw() }
        )

        try await freeze.freeze(timeout: 0.05)
        let initiallyFrozen = await freeze.isFrozen()
        XCTAssertTrue(initiallyFrozen)

        try await Task.sleep(for: .milliseconds(200))
        let frozenAfterTimeout = await freeze.isFrozen()
        let thawCount = await hooks.thawCount
        XCTAssertFalse(frozenAfterTimeout)
        XCTAssertEqual(thawCount, 1)

        // Lifecycle permit was released by auto-thaw.
        let job = try await jobs.start(.backup)
        _ = try await jobs.succeed(job.id, reference: "abcd1234")
    }

    func testRouterDispatchesLifecycleEndpointsOnV1AndV2() async throws {
        let root = try makePrivateDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storageDir = root.appendingPathComponent("backups", isDirectory: true)
        let jobsDir = root.appendingPathComponent("jobs", isDirectory: true)
        let logsDir = root.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        let storage = try SupervisorBackupStorage(directory: storageDir)
        let jobs = try SupervisorJobs(directory: jobsDir)
        let log = try SupervisorLog(directory: logsDir)
        let freeze = SupervisorBackupFreezeController(jobs: jobs, freezeCore: {}, thawCore: {})
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: log),
            jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage),
            listings: SupervisorBackupListingEndpoint(storage: storage),
            deleteBackup: SupervisorBackupDeleteEndpoint { _, _ in
                XCTFail("Delete endpoint should not handle lifecycle routes")
            },
            backupLifecycle: SupervisorBackupLifecycleEndpoint(storage: storage, freeze: freeze)
        )

        for prefix in ["", "/v2"] {
            let options = await router.response(to: request(
                method: "POST", target: "\(prefix)/backups/options",
                body: Data(#"{"days_until_stale":7}"#.utf8)
            ))
            XCTAssertEqual(options.status, 200)

            let reload = await router.response(to: request(method: "POST", target: "\(prefix)/backups/reload"))
            XCTAssertEqual(reload.status, 200)

            let frozen = await router.response(to: request(method: "POST", target: "\(prefix)/backups/freeze"))
            XCTAssertEqual(frozen.status, 200)

            let thawed = await router.response(to: request(method: "POST", target: "\(prefix)/backups/thaw"))
            XCTAssertEqual(thawed.status, 200)
        }
    }

    private actor HookCounter {
        var freezeCount = 0
        var thawCount = 0
        func recordFreeze() { freezeCount += 1 }
        func recordThaw() { thawCount += 1 }
    }

    private func makePrivateDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func request(method: String, target: String, body: Data = Data()) -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: method, target: target, range: nil, body: body, upload: nil)
    }

    private func object(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let data) = response.body else { throw CocoaError(.fileReadCorruptFile) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
