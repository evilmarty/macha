import Foundation
import XCTest
import os

@testable import MachaCore

@MainActor
final class SupervisorJobsTests: XCTestCase {
    func testLifecycleAndBackupOperationsAreMutuallyExclusive() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let permit = try await jobs.beginLifecycleChange()
        try await jobs.authorizeLifecycleChange(permit)
        do {
            try await jobs.authorizeLifecycleChange(UUID())
            XCTFail("Authorized another lifecycle operation")
        } catch SupervisorJobError.invalidTransition {}
        do {
            _ = try await jobs.start(.backup)
            XCTFail("Backup started during a lifecycle change")
        } catch SupervisorJobError.busy {}
        do {
            try await jobs.endLifecycleChange(UUID())
            XCTFail("Released another lifecycle operation")
        } catch SupervisorJobError.invalidTransition {}
        try await jobs.endLifecycleChange(permit)
        let job = try await jobs.start(.restore)
        try await jobs.authorizeRestoreLifecycle(job.id)
        do {
            try await jobs.authorizeRestoreLifecycle(UUID())
            XCTFail("Authorized another restore's lifecycle operation")
        } catch SupervisorJobError.invalidTransition {}
        do {
            _ = try await jobs.beginLifecycleChange()
            XCTFail("Lifecycle change started during a restore")
        } catch SupervisorJobError.busy {}
        try await jobs.requireRecovery(job.id)
        do {
            _ = try await jobs.beginLifecycleChange()
            XCTFail("Lifecycle change started during recovery")
        } catch SupervisorJobError.recoveryRequired {}
    }

    func testSerializesJobsAndPersistsCompletion() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var store: SupervisorJobs? = try SupervisorJobs(directory: directory)
        let job = try await XCTUnwrap(store).start(.backup)
        do {
            _ = try await XCTUnwrap(store).start(.restore)
            XCTFail("Concurrent job was accepted")
        } catch SupervisorJobError.busy {}
        XCTAssertThrowsError(try SupervisorJobs(directory: directory))
        let finished = try await XCTUnwrap(store).succeed(job.id, reference: "12345678")
        XCTAssertEqual(finished.state, .succeeded)
        store = nil
        let reopened = try SupervisorJobs(directory: directory)
        let loaded = try await reopened.get(job.id)
        XCTAssertEqual(loaded, finished)
        let next = try await reopened.start(.restore)
        XCTAssertEqual(next.state, .running)
    }

    func testProgressUpdatesNotifyObserverAndClearOnCompletion() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let events = OSAllocatedUnfairLock<[(SupervisorJob.Kind?, Int?, String?)]>(initialState: [])
        let jobs = try SupervisorJobs(
            directory: directory,
            onProgressChange: { job in
                events.withLock {
                    $0.append((job?.kind, job?.progress, job?.stage))
                }
            })
        let job = try await jobs.start(.backup)
        _ = await jobs.updateProgress(job.id, progress: 40, stage: "archiving")
        _ = await jobs.updateProgress(job.id, progress: 40, stage: "archiving")
        _ = await jobs.updateActiveProgress(85, stage: "copying")
        _ = try await jobs.succeed(job.id, reference: "12345678")

        let recorded = events.withLock { $0 }
        XCTAssertEqual(recorded.count, 4)
        XCTAssertEqual(recorded[0].0, .backup)
        XCTAssertNil(recorded[0].1)
        XCTAssertNil(recorded[0].2)
        XCTAssertEqual(recorded[1].0, .backup)
        XCTAssertEqual(recorded[1].1, 40)
        XCTAssertEqual(recorded[1].2, "archiving")
        XCTAssertEqual(recorded[2].0, .backup)
        XCTAssertEqual(recorded[2].1, 85)
        XCTAssertEqual(recorded[2].2, "copying")
        XCTAssertNil(recorded[3].0)
        XCTAssertNil(recorded[3].1)
        XCTAssertNil(recorded[3].2)
    }

    func testInterruptedJobBlocksUntilExplicitRecovery() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var first: SupervisorJobs? = try SupervisorJobs(directory: directory)
        let job = try await XCTUnwrap(first).start(.restore)
        first = nil
        var reopened: SupervisorJobs? = try SupervisorJobs(directory: directory)
        let interrupted = try await XCTUnwrap(reopened).interrupted()
        XCTAssertEqual(interrupted?.id, job.id)
        do {
            _ = try await XCTUnwrap(reopened).start(.backup)
            XCTFail("An interrupted job did not block a new one")
        } catch SupervisorJobError.recoveryRequired {}
        do {
            _ = try await XCTUnwrap(reopened).fail(job.id, message: "not yet recovered")
            XCTFail("An interrupted job was cleared without recovery")
        } catch SupervisorJobError.recoveryRequired {}
        let failed = try await XCTUnwrap(reopened).failAfterRecovery(job.id, message: "Interrupted")
        XCTAssertEqual(failed.state, .failed)
        reopened = nil
        let afterRecovery = try SupervisorJobs(directory: directory)
        let loaded = try await afterRecovery.get(job.id)
        XCTAssertEqual(loaded?.error, "Interrupted")
        _ = try await afterRecovery.start(.backup)
    }

    func testRejectsCorruptOrNonprivateRecords() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let filename = "\(UUID().uuidString.lowercased()).plist"
        let file = directory.appendingPathComponent(filename)
        try Data("invalid".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertThrowsError(try SupervisorJobs(directory: directory))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try SupervisorJobs(directory: directory))
    }

    func testInterruptedCompletionCannotBeReportedAsSuccessful() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var store: SupervisorJobs? = try SupervisorJobs(directory: directory)
        let running = try await XCTUnwrap(store).start(.backup)
        _ = try await XCTUnwrap(store).succeed(running.id, reference: "12345678")
        store = nil
        let marker = directory.appendingPathComponent(".pending")
        try PropertyListEncoder().encode(running).write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        let reopened = try SupervisorJobs(directory: directory)
        let loaded = try await reopened.get(running.id)
        XCTAssertEqual(loaded?.state, .running)
        do {
            _ = try await reopened.start(.backup)
            XCTFail("An ambiguous completion did not require recovery")
        } catch SupervisorJobError.recoveryRequired {}
        _ = try await reopened.failAfterRecovery(running.id, message: "Interrupted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testReconciledCompletionCanBeRecovered() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var first: SupervisorJobs? = try SupervisorJobs(directory: directory)
        let job = try await XCTUnwrap(first).start(.backup)
        first = nil
        let reopened = try SupervisorJobs(directory: directory)
        let result = try await reopened.succeedAfterRecovery(job.id, reference: "12345678")
        XCTAssertEqual(result.state, .succeeded)
        XCTAssertEqual(result.reference, "12345678")
    }

    func testRestoreCanCompleteWithoutInventingABackupReference() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var first: SupervisorJobs? = try SupervisorJobs(directory: directory)
        let job = try await XCTUnwrap(first).start(.restore)
        first = nil
        let reopened = try SupervisorJobs(directory: directory)
        let completed = try await reopened.succeedRestoreAfterRecovery(job.id)
        XCTAssertEqual(completed.state, .succeeded)
        XCTAssertNil(completed.reference)
        let loaded = try await reopened.get(job.id)
        XCTAssertEqual(loaded, completed)
    }

    func testRecoveredRestoreHoldsLifecycleUntilFinalization() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let job = try await jobs.start(.restore)
        try await jobs.requireRecovery(job.id)
        _ = try await jobs.succeedRestoreAfterRecoveryForFinalization(job.id)
        let reported = try await jobs.reported(job.id)
        XCTAssertEqual(reported?.state, .running)
        do {
            _ = try await jobs.beginLifecycleChange()
            XCTFail("Lifecycle started before restore finalization")
        } catch SupervisorJobError.busy {}
        try await jobs.completeRestoreFinalization(job.id)
        let permit = try await jobs.beginLifecycleChange()
        try await jobs.endLifecycleChange(permit)
    }

    func testCompletionNotificationsSurviveRestartUntilAcknowledged() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var store: SupervisorJobs? = try SupervisorJobs(directory: directory)
        let job = try await XCTUnwrap(store).start(.backup)
        _ = try await XCTUnwrap(store).succeed(job.id, reference: "12345678")
        store = nil
        store = try SupervisorJobs(directory: directory)
        let pending = try await XCTUnwrap(store).pendingNotifications()
        XCTAssertEqual(pending.map(\.id), [job.id])
        try await XCTUnwrap(store).acknowledgeNotification(job.id)
        store = nil
        let reopened = try SupervisorJobs(directory: directory)
        let remaining = try await reopened.pendingNotifications()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testUncertainRunningJobRequiresExplicitRecovery() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorJobs(directory: directory)
        let job = try await store.start(.backup)
        try await store.requireRecovery(job.id)
        do {
            _ = try await store.succeed(job.id, reference: "12345678")
            XCTFail("Uncertain job completed without recovery")
        } catch SupervisorJobError.recoveryRequired {}
        let interrupted = try await store.interrupted()
        XCTAssertEqual(interrupted?.id, job.id)
        _ = try await store.failAfterRecovery(job.id, message: "Reconciled")
    }

    func testInterruptedFirstWriteRequiresRecoveryAndRemovesTemporaryFile() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var first: SupervisorJobs? = try SupervisorJobs(directory: directory)
        let job = try await XCTUnwrap(first).start(.backup)
        first = nil
        let record = directory.appendingPathComponent("\(job.id.uuidString.lowercased()).plist")
        try FileManager.default.removeItem(at: record)
        let pending = directory.appendingPathComponent(".pending")
        try PropertyListEncoder().encode(job).write(to: pending)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pending.path)
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString.lowercased()).tmp")
        try Data("incomplete".utf8).write(to: temporary)
        let reopened = try SupervisorJobs(directory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        let loaded = try await reopened.get(job.id)
        XCTAssertEqual(loaded, job)
        _ = try await reopened.failAfterRecovery(job.id, message: "Interrupted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
    }

    func testStorageFailureStopsFurtherOperations() async throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try SupervisorJobs(directory: directory)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        do {
            _ = try await store.start(.backup)
            XCTFail("Job started despite unwritable storage")
        } catch is POSIXError {}
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        do {
            _ = try await store.start(.backup)
            XCTFail("Storage failure did not block later jobs")
        } catch SupervisorJobError.storageUnavailable {}
    }

    func testCloseReleasesLockForImmediateReopen() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try SupervisorJobs(directory: directory)
        XCTAssertThrowsError(try SupervisorJobs(directory: directory)) { error in
            XCTAssertEqual(error as? SupervisorJobError, .inUse)
        }
        await first.closeStorage()
        let second = try SupervisorJobs(directory: directory)
        let pending = try await second.pendingNotifications()
        XCTAssertTrue(pending.isEmpty)
        await second.closeStorage()
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
    }
}
