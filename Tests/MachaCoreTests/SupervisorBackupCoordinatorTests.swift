import Foundation
import XCTest

@testable import MachaCore

@MainActor
final class SupervisorBackupCoordinatorTests: XCTestCase {
    private enum Failure: Error { case expected }

    private actor Notifications {
        private(set) var attempts = 0

        func send(_ job: SupervisorJob) throws {
            attempts += 1
            if attempts == 1 { throw Failure.expected }
        }
    }

    func testSerializesBackupAndRetriesCompletionNotification() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let notifications = Notifications()
        let coordinator = SupervisorBackupCoordinator(jobs: jobs) { job in
            try await notifications.send(job)
        }
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let job = try await coordinator.startBackup { _ in
            for await _ in stream { return "12345678" }
            throw Failure.expected
        }
        do {
            _ = try await coordinator.startBackup { _ in "87654321" }
            XCTFail("Concurrent backup was accepted")
        } catch SupervisorJobError.busy {}
        continuation.yield(())
        try await waitUntil { await notifications.attempts == 1 }
        let completed = try await jobs.get(job.id)
        XCTAssertEqual(completed?.state, .succeeded)
        let pending = try await jobs.pendingNotifications()
        XCTAssertEqual(pending.map(\.id), [job.id])
        try await waitUntil {
            try await coordinator.retryNotifications()
            return try await jobs.pendingNotifications().isEmpty
        }
        let remaining = try await jobs.pendingNotifications()
        XCTAssertTrue(remaining.isEmpty)
        let attempts = await notifications.attempts
        XCTAssertEqual(attempts, 2)
    }

    func testSynchronousBackupWaitsForCompletionAndReturnsSlug() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let coordinator = SupervisorBackupCoordinator(jobs: jobs) { _ in }
        let completed = try await coordinator.startBackup({ _ in "abcd1234" }, background: false)
        XCTAssertEqual(completed.state, .succeeded)
        XCTAssertEqual(completed.reference, "abcd1234")
    }

    func testUncertainBackupRemainsPendingForRecovery() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let coordinator = SupervisorBackupCoordinator(jobs: jobs) { _ in
            XCTFail("An uncertain backup sent a completion event")
        }
        let job = try await coordinator.startBackup { _ in throw Failure.expected }
        try await waitUntil { try await jobs.interrupted() != nil }
        let interrupted = try await jobs.interrupted()
        XCTAssertEqual(interrupted?.id, job.id)
        do {
            _ = try await coordinator.startBackup { _ in "12345678" }
            XCTFail("Backup started before reconciliation")
        } catch SupervisorJobError.recoveryRequired {}
    }

    func testCleanBackupFailureReportsErrorAndReleasesJobSlot() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobsDir = directory.appendingPathComponent("jobs")
        let storageDir = directory.appendingPathComponent("backups")
        for path in [jobsDir, storageDir] {
            try FileManager.default.createDirectory(
                at: path, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: storageDir)
        let coordinator = SupervisorBackupCoordinator(jobs: jobs) { _ in }
        let job = try await coordinator.startBackup(
            { job in
                _ = try await storage.createWorkspace(job: job.id, slug: "12345678")
                throw Failure.expected
            },
            cleanFailure: { job, error in
                try await SupervisorBackupCoordinator.cleanFailedBackup(job: job, error: error, storage: storage)
            })
        try await waitUntil { try await jobs.get(job.id)?.state == .failed }
        let failed = try await jobs.get(job.id)
        XCTAssertEqual(failed?.error, "Backup creation failed.")
        let another = try await jobs.start(.backup)
        _ = try await jobs.fail(another.id, message: "done")
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: storageDir.appendingPathComponent("work").path).isEmpty)
    }

    func testUncertainHookFailureRetainsWorkspaceForRecovery() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobsDir = directory.appendingPathComponent("jobs")
        let storageDir = directory.appendingPathComponent("backups")
        for path in [jobsDir, storageDir] {
            try FileManager.default.createDirectory(
                at: path, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: storageDir)
        let coordinator = SupervisorBackupCoordinator(jobs: jobs) { _ in
            XCTFail("An uncertain backup sent a completion event")
        }
        let job = try await coordinator.startBackup(
            { job in
                _ = try await storage.createWorkspace(job: job.id, slug: "12345678")
                throw SupervisorBackupHookFailure(operationError: Failure.expected, cleanupError: nil)
            },
            cleanFailure: { job, error in
                try await SupervisorBackupCoordinator.cleanFailedBackup(job: job, error: error, storage: storage)
            })
        try await waitUntil { try await jobs.interrupted() != nil }
        let interrupted = try await jobs.interrupted()
        XCTAssertEqual(interrupted?.id, job.id)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: storageDir.appendingPathComponent("work").path).count, 1
        )
    }

    func testUncertainPublicationRetainsWorkspaceForRecovery() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobsDir = directory.appendingPathComponent("jobs")
        let storageDir = directory.appendingPathComponent("backups")
        for path in [jobsDir, storageDir] {
            try FileManager.default.createDirectory(
                at: path, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: storageDir)
        let coordinator = SupervisorBackupCoordinator(jobs: jobs) { _ in
            XCTFail("Uncertain publication sent a completion event")
        }
        let job = try await coordinator.startBackup(
            { job in
                _ = try await storage.createWorkspace(job: job.id, slug: "12345678")
                throw SupervisorBackupStorageError.uncertainPublication
            },
            cleanFailure: { job, error in
                try await SupervisorBackupCoordinator.cleanFailedBackup(job: job, error: error, storage: storage)
            })
        try await waitUntil {
            let interrupted = try await jobs.interrupted()
            let current = try await jobs.get(job.id)
            return interrupted != nil || current?.state == .failed
        }
        let interrupted = try await jobs.interrupted()
        XCTAssertEqual(interrupted?.id, job.id)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: storageDir.appendingPathComponent("work").path).count, 1
        )
    }

    func testRetryDoesNotSendRestoreNotifications() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let restore = try await jobs.start(.restore)
        _ = try await jobs.succeedRestore(restore.id)
        let coordinator = SupervisorBackupCoordinator(jobs: jobs) { _ in
            XCTFail("Backup coordinator sent a restore notification")
        }
        try await coordinator.retryNotifications()
        let pending = try await jobs.pendingNotifications()
        XCTAssertEqual(pending.map(\.id), [restore.id])
    }

    func testInterruptedBackupRequiresStoppedGuestsAndDiscardsUnpublishedWork() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobsDir = directory.appendingPathComponent("jobs")
        let backups = directory.appendingPathComponent("backups")
        for path in [jobsDir, backups] {
            try FileManager.default.createDirectory(
                at: path, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: backups)
        let coordinator = SupervisorBackupCoordinator(jobs: jobs) { _ in }
        let job = try await jobs.start(.backup)
        let workspace = try await storage.createWorkspace(job: job.id, slug: "12345678")
        try await jobs.requireRecovery(job.id)
        do {
            try await coordinator.recoverInterrupted(storage: storage, guestsStopped: false)
            XCTFail("Recovered without stopped guests")
        } catch SupervisorJobError.recoveryRequired {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.path))
        try await coordinator.recoverInterrupted(storage: storage, guestsStopped: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path))
        let failed = try await jobs.get(job.id)
        XCTAssertEqual(failed?.state, .failed)
        let next = try await jobs.start(.backup)
        _ = try await jobs.fail(next.id, message: "done")
    }

    func testInterruptedBackupWithoutWorkspaceCanBeFailed() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobsDir = directory.appendingPathComponent("jobs")
        let backups = directory.appendingPathComponent("backups")
        for path in [jobsDir, backups] {
            try FileManager.default.createDirectory(
                at: path, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: backups)
        let coordinator = SupervisorBackupCoordinator(jobs: jobs) { _ in }
        let job = try await jobs.start(.backup)
        try await jobs.requireRecovery(job.id)
        try await coordinator.recoverInterrupted(storage: storage, guestsStopped: true)
        let result = try await jobs.get(job.id)
        XCTAssertEqual(result?.state, .failed)
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for backup coordinator")
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
    }
}
