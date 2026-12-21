import Foundation
import XCTest

@testable import MachaCore

@MainActor
final class SupervisorBackupHooksTests: XCTestCase {
    private enum Failure: Error, Equatable {
        case start, archive, end
    }

    private actor Events {
        var values: [String] = []
        func append(_ value: String) { values.append(value) }
    }

    func testArchivesBetweenStartAndEnd() async throws {
        let events = Events()
        let result = try await SupervisorBackupHooks.perform(
            start: { await events.append("start") },
            archive: {
                await events.append("archive")
                return "archived"
            },
            end: { await events.append("end") }
        )
        let recorded = await events.values
        XCTAssertEqual(result, "archived")
        XCTAssertEqual(recorded, ["start", "archive", "end"])
    }

    func testFailedStartAttemptsCleanupWithoutArchiving() async throws {
        let events = Events()
        do {
            _ = try await SupervisorBackupHooks.perform(
                start: {
                    await events.append("start")
                    throw Failure.start
                },
                archive: { await events.append("archive") },
                end: { await events.append("end") }
            )
            XCTFail("Failed start was accepted")
        } catch let failure as SupervisorBackupHookFailure {
            XCTAssertEqual(failure.operationError as? Failure, .start)
            XCTAssertNil(failure.cleanupError)
        }
        let recorded = await events.values
        XCTAssertEqual(recorded, ["start", "end"])
    }

    func testBothOperationAndCleanupFailuresAreRetained() async throws {
        do {
            _ =
                try await SupervisorBackupHooks.perform(
                    start: {},
                    archive: { throw Failure.archive },
                    end: { throw Failure.end }
                ) as Void
            XCTFail("Failed cleanup was accepted")
        } catch let failure as SupervisorBackupHookFailure {
            XCTAssertEqual(failure.operationError as? Failure, .archive)
            XCTAssertEqual(failure.cleanupError as? Failure, .end)
        }
    }

    func testFailedArchiveAttemptsCleanupAndPreservesFailure() async throws {
        let events = Events()
        do {
            _ =
                try await SupervisorBackupHooks.perform(
                    start: {},
                    archive: { throw Failure.archive },
                    end: { await events.append("end") }
                ) as Void
            XCTFail("Failed archive was accepted")
        } catch Failure.archive {}
        let recorded = await events.values
        XCTAssertEqual(recorded, ["end"])
    }

    func testCancellationStillRunsUncancelledCleanup() async throws {
        let events = Events()
        let task = Task {
            try await SupervisorBackupHooks.perform(
                start: { await events.append("start") },
                archive: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try Task.checkCancellation()
                },
                end: {
                    try Task.checkCancellation()
                    await events.append("end")
                }
            )
        }
        do {
            try await task.value
            XCTFail("Cancellation was ignored")
        } catch is CancellationError {}
        let recorded = await events.values
        XCTAssertEqual(recorded, ["start", "end"])
    }

    func testCancellationBeforeStartDoesNotInvokeHooks() async throws {
        let events = Events()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await SupervisorBackupHooks.perform(
                start: { await events.append("start") },
                archive: {},
                end: { await events.append("end") }
            )
        }
        do {
            try await task.value
            XCTFail("Cancellation was ignored")
        } catch is CancellationError {}
        let recorded = await events.values
        XCTAssertTrue(recorded.isEmpty)
    }

    func testCancellationAfterArchiveDoesNotReportSuccess() async throws {
        let events = Events()
        let task = Task {
            try await SupervisorBackupHooks.perform(
                start: {},
                archive: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return "archived"
                },
                end: { await events.append("end") }
            )
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled archive was reported as successful")
        } catch is CancellationError {}
        let recorded = await events.values
        XCTAssertEqual(recorded, ["end"])
    }
}
