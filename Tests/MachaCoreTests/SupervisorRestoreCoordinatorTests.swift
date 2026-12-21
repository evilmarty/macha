import Foundation
import XCTest

@testable import MachaCore

@MainActor
final class SupervisorRestoreCoordinatorTests: XCTestCase {
    private enum Failure: Error { case expected }

    private actor Recorder {
        var steps: [String] = []
        func add(_ step: String) { steps.append(step) }
    }

    func testRestoreFinishesOnlyAfterRestartAndFinalizesBeforeNotification() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let recorder = Recorder()
        let coordinator = SupervisorRestoreCoordinator(
            jobs: jobs,
            attention: { _, _ in
                XCTFail("Successful restore requires no attention")
            },
            notify: { job in
                XCTAssertEqual(job.state, .succeeded)
                await recorder.add("notify")
            }
        )
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let job = try await coordinator.startRestore(
            validate: { _ in
                await recorder.add("validate")
                return "archive"
            },
            stopCore: { _ in await recorder.add("stop") },
            restore: { _, archive in
                XCTAssertEqual(archive, "archive")
                await recorder.add("restore")
            },
            restartCore: { _ in
                await recorder.add("restart")
                for await _ in stream { return }
                throw Failure.expected
            },
            finalize: { completed in
                XCTAssertEqual(completed.state, .succeeded)
                await recorder.add("finalize")
            }
        )
        try await waitUntil { await recorder.steps.contains("restart") }
        let running = try await jobs.get(job.id)
        XCTAssertEqual(running?.state, .running)
        continuation.yield(())
        try await waitUntil { await recorder.steps.contains("notify") }
        let completed = try await jobs.get(job.id)
        XCTAssertEqual(completed?.state, .succeeded)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["validate", "stop", "restore", "restart", "finalize", "notify"])
    }

    func testSynchronousRestoreWaitsForCompletion() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let recorder = Recorder()
        let coordinator = SupervisorRestoreCoordinator(
            jobs: jobs,
            attention: { _, _ in
                XCTFail("Successful restore requires no attention")
            },
            notify: { _ in await recorder.add("notify") }
        )
        let completed = try await coordinator.startRestore(
            background: false,
            validate: { _ in
                await recorder.add("validate")
                return "archive"
            },
            stopCore: { _ in await recorder.add("stop") },
            restore: { _, _ in await recorder.add("restore") },
            restartCore: { _ in await recorder.add("restart") },
            finalize: { _ in await recorder.add("finalize") }
        )
        XCTAssertEqual(completed.state, .succeeded)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["validate", "stop", "restore", "restart", "finalize", "notify"])
    }

    func testInvalidArchiveDoesNotStopCore() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let recorder = Recorder()
        let coordinator = SupervisorRestoreCoordinator(
            jobs: jobs,
            attention: { _, _ in
                XCTFail("Invalid archive requires no attention")
            },
            notify: { _ in await recorder.add("notify") }
        )
        let job = try await coordinator.startRestore(
            validate: { _ -> String in throw Failure.expected },
            stopCore: { _ in await recorder.add("stop") },
            restore: { _, _ in await recorder.add("restore") },
            restartCore: { _ in await recorder.add("restart") },
            finalize: { _ in await recorder.add("finalize") }
        )
        try await waitUntil { await recorder.steps.contains("notify") }
        let failed = try await jobs.get(job.id)
        XCTAssertEqual(failed?.state, .failed)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["notify"])
    }

    func testFailureAfterStoppingRequiresManualAttentionWithoutReportingSuccess() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let recorder = Recorder()
        let coordinator = SupervisorRestoreCoordinator(
            jobs: jobs,
            attention: { _, stage in
                if case .restoration = stage { await recorder.add("attention") }
            },
            notify: { _ in await recorder.add("notify") }
        )
        let job = try await coordinator.startRestore(
            validate: { _ in "archive" },
            stopCore: { _ in await recorder.add("stop") },
            restore: { _, _ in throw Failure.expected },
            restartCore: { _ in await recorder.add("restart") },
            finalize: { _ in await recorder.add("finalize") }
        )
        try await waitUntil { await recorder.steps.contains("attention") }
        let interrupted = try await jobs.interrupted()
        XCTAssertEqual(interrupted?.id, job.id)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["stop", "attention"])
    }

    func testUncertainValidationHelperShutdownRequiresManualAttention() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let recorder = Recorder()
        let coordinator = SupervisorRestoreCoordinator(
            jobs: jobs,
            attention: { _, stage in
                if case .validation = stage { await recorder.add("attention") }
            },
            notify: { _ in await recorder.add("notify") }
        )
        let job = try await coordinator.startRestore(
            validate: { _ -> String in
                throw SupervisorRestorePipeline.Error.recoveryRequired("Staging recovery required")
            },
            stopCore: { _ in await recorder.add("stop") },
            restore: { _, _ in await recorder.add("restore") },
            restartCore: { _ in await recorder.add("restart") },
            finalize: { _ in await recorder.add("finalize") }
        )
        try await waitUntil { await recorder.steps.contains("attention") }
        let interrupted = try await jobs.interrupted()
        XCTAssertEqual(interrupted?.id, job.id)
        let steps = await recorder.steps
        XCTAssertEqual(steps, ["attention"])
    }

    func testNotificationRetryWaitsForFinalization() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let recorder = Recorder()
        let coordinator = SupervisorRestoreCoordinator(
            jobs: jobs,
            attention: { _, _ in
                XCTFail("Successful finalization requires no attention")
            },
            notify: { _ in await recorder.add("notify") }
        )
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        _ = try await coordinator.startRestore(
            validate: { _ in "archive" },
            stopCore: { _ in },
            restore: { _, _ in },
            restartCore: { _ in },
            finalize: { _ in
                await recorder.add("finalizing")
                for await _ in stream { return }
                throw Failure.expected
            }
        )
        try await waitUntil { await recorder.steps.contains("finalizing") }
        do {
            _ = try await jobs.start(.backup)
            XCTFail("Backup started during restore finalization")
        } catch SupervisorJobError.busy {}
        try await coordinator.retryNotifications()
        let before = await recorder.steps
        XCTAssertEqual(before, ["finalizing"])
        continuation.yield(())
        try await waitUntil { await recorder.steps.contains("notify") }
        _ = try await jobs.start(.backup)
    }

    func testFailedFinalizationBlocksFurtherJobs() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let recorder = Recorder()
        let coordinator = SupervisorRestoreCoordinator(
            jobs: jobs,
            attention: { _, stage in
                if case .finalization = stage { await recorder.add("attention") }
            },
            notify: { _ in await recorder.add("notify") }
        )
        let job = try await coordinator.startRestore(
            validate: { _ in "archive" },
            stopCore: { _ in },
            restore: { _, _ in },
            restartCore: { _ in },
            finalize: { _ in throw Failure.expected }
        )
        try await waitUntil { await recorder.steps.contains("attention") }
        let interrupted = try await jobs.interrupted()
        XCTAssertEqual(interrupted?.id, job.id)
        XCTAssertEqual(interrupted?.state, .succeeded)
        let reported = try await jobs.reported(job.id)
        XCTAssertEqual(reported?.state, .running)
        try await coordinator.retryNotifications()
        let steps = await recorder.steps
        XCTAssertFalse(steps.contains("notify"))
        do {
            _ = try await jobs.start(.backup)
            XCTFail("Backup started before restore cleanup was resolved")
        } catch SupervisorJobError.recoveryRequired {}
    }

    func testFailedCompletionNotificationRemainsRetryableWithoutRecovery() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let recorder = Recorder()
        let coordinator = SupervisorRestoreCoordinator(
            jobs: jobs,
            attention: { _, _ in
                XCTFail("Notification failures do not require restore recovery")
            },
            notify: { _ in
                await recorder.add("notify")
                throw Failure.expected
            }
        )
        let job = try await coordinator.startRestore(
            validate: { _ in "archive" }, stopCore: { _ in }, restore: { _, _ in },
            restartCore: { _ in }, finalize: { _ in }
        )
        try await waitUntil { await recorder.steps.contains("notify") }
        let completed = try await jobs.get(job.id)
        XCTAssertEqual(completed?.state, .succeeded)
        let interrupted = try await jobs.interrupted()
        XCTAssertNil(interrupted)
        let pending = try await jobs.pendingNotifications()
        XCTAssertEqual(pending.map(\.id), [job.id])
        _ = try await jobs.start(.backup)
    }

    func testInvalidArchiveNotificationFailureRemainsRetryable() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let recorder = Recorder()
        let coordinator = SupervisorRestoreCoordinator(
            jobs: jobs,
            attention: { _, _ in
                XCTFail("Notification failures do not require restore recovery")
            },
            notify: { _ in
                await recorder.add("notify")
                throw Failure.expected
            }
        )
        let job = try await coordinator.startRestore(
            validate: { _ -> String in throw Failure.expected },
            stopCore: { _ in XCTFail("Invalid archive stopped Core") },
            restore: { _, _ in XCTFail("Invalid archive restored") },
            restartCore: { _ in XCTFail("Invalid archive restarted Core") },
            finalize: { _ in XCTFail("Invalid archive finalized") }
        )
        try await waitUntil { await recorder.steps.contains("notify") }
        let failed = try await jobs.get(job.id)
        XCTAssertEqual(failed?.state, .failed)
        let interrupted = try await jobs.interrupted()
        XCTAssertNil(interrupted)
        let pending = try await jobs.pendingNotifications()
        XCTAssertEqual(pending.map(\.id), [job.id])
        _ = try await jobs.start(.backup)
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for restore coordinator")
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
    }
}
