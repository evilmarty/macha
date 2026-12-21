import Foundation
import XCTest

@testable import MachaCore

final class SupervisorRestoreJournalTests: XCTestCase {
    func testCommitRetainsOriginalAndRecoveryDetectsSwap() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        XCTAssertEqual(try journal.inspect(), .building(fixture.job))
        try journal.prepare(job: fixture.job)
        XCTAssertEqual(try journal.inspect(), .prepared(fixture.job))
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "original")

        let reopened = SupervisorRestoreJournal(directory: fixture.root)
        try reopened.commit(job: fixture.job)
        XCTAssertEqual(try reopened.inspect(), .swapped(fixture.job))
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "restored")
        XCTAssertEqual(
            try String(contentsOf: fixture.candidate.appendingPathComponent("marker"), encoding: .utf8), "original")
        try reopened.commit(job: fixture.job)
        XCTAssertEqual(try reopened.inspect(), .swapped(fixture.job))
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "restored")
        XCTAssertEqual(
            try String(contentsOf: fixture.candidate.appendingPathComponent("marker"), encoding: .utf8), "original")
        XCTAssertThrowsError(try reopened.prepare(job: fixture.job))
    }

    func testReservedPasswordFilePreventsPreparation() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let instruction = fixture.candidate.appendingPathComponent(".HA_RESTORE")
        try Data("synthetic".utf8).write(to: instruction)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        XCTAssertThrowsError(try journal.prepare(job: fixture.job))
        XCTAssertEqual(try journal.inspect(), .building(fixture.job))
        XCTAssertTrue(FileManager.default.fileExists(atPath: instruction.path))
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "original")
    }

    func testChangedCandidateCannotBeCommitted() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.prepare(job: fixture.job)
        try FileManager.default.moveItem(
            at: fixture.candidate,
            to: fixture.parent.appendingPathComponent("displaced"))
        try FileManager.default.createDirectory(
            at: fixture.candidate, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try journal.inspect())
        XCTAssertThrowsError(try journal.commit(job: fixture.job))
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "original")
    }

    func testFinalizationRequiresSuccessfulRestoreAndPreservesLiveConfiguration() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sentinel = fixture.root.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(
            at: fixture.live.appendingPathComponent("link"),
            withDestinationURL: sentinel)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.prepare(job: fixture.job)
        try journal.commit(job: fixture.job)

        XCTAssertThrowsError(try journal.finalize(job: fixture.restoreJob(state: .running)))
        XCTAssertEqual(try journal.inspect(), .swapped(fixture.job))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.candidate.path))

        let liveMarker = fixture.live.appendingPathComponent("marker")
        let liveHandle = try FileHandle(forWritingTo: liveMarker)
        defer { try? liveHandle.close() }
        try liveHandle.seekToEnd()
        try liveHandle.write(contentsOf: Data("-running".utf8))
        try journal.finalize(job: fixture.restoreJob(state: .succeeded))
        XCTAssertEqual(try journal.inspect(), .none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.parent.path))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        XCTAssertEqual(try String(contentsOf: liveMarker, encoding: .utf8), "restored-running")
    }

    func testFinalizationResumesAfterInterruptedCleanup() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.prepare(job: fixture.job)
        try journal.commit(job: fixture.job)
        try fixture.markFinalizing()
        try FileManager.default.removeItem(at: fixture.candidate.appendingPathComponent("marker"))
        XCTAssertEqual(try journal.inspect(), .finalizing(fixture.job))
        try journal.finalize(job: fixture.restoreJob(state: .succeeded))
        XCTAssertEqual(try journal.inspect(), .none)
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "restored")
    }

    func testFinalizationResumesAfterWorkspaceWasRemoved() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.prepare(job: fixture.job)
        try journal.commit(job: fixture.job)
        try fixture.markFinalizing()
        try FileManager.default.removeItem(at: fixture.parent)
        XCTAssertEqual(try journal.inspect(), .finalizing(fixture.job))
        try journal.finalize(job: fixture.restoreJob(state: .succeeded))
        XCTAssertEqual(try journal.inspect(), .none)
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "restored")
    }

    func testInterruptedCandidateCanBeAbortedWithoutTouchingOriginalOrSymlinkTarget() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sentinel = fixture.root.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(
            at: fixture.candidate.appendingPathComponent("link"),
            withDestinationURL: sentinel)
        try Data("password".utf8).write(to: fixture.candidate.appendingPathComponent(".HA_RESTORE"))
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.abort(job: fixture.restoreJob(state: .running))
        XCTAssertEqual(try journal.inspect(), .none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.parent.path))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "original")
    }

    func testPreparedRestoreCanBeAbortedWithoutChangingOriginal() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.prepare(job: fixture.job)
        try journal.abort(job: fixture.restoreJob(state: .running))
        XCTAssertEqual(try journal.inspect(), .none)
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "original")
    }

    func testStartupRemainsBlockedUntilRestoreIsReconciled() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        XCTAssertThrowsError(try SupervisorRestoreJournal.requireClearForStartup(directory: fixture.root))
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.abort(job: fixture.restoreJob(state: .running))
        XCTAssertNoThrow(try SupervisorRestoreJournal.requireClearForStartup(directory: fixture.root))
    }

    func testOnlyMatchingRunningRestoreCanStartAfterSwap() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        let running = fixture.restoreJob(state: .running)
        XCTAssertThrowsError(
            try SupervisorRestoreJournal.requireClearForStartup(
                directory: fixture.root, completingRestore: running
            ))
        try journal.prepare(job: fixture.job)
        XCTAssertThrowsError(
            try SupervisorRestoreJournal.requireClearForStartup(
                directory: fixture.root, completingRestore: running
            ))
        try journal.commit(job: fixture.job)
        XCTAssertThrowsError(try SupervisorRestoreJournal.requireClearForStartup(directory: fixture.root))
        XCTAssertThrowsError(
            try SupervisorRestoreJournal.requireClearForStartup(
                directory: fixture.root, completingRestore: fixture.restoreJob(state: .succeeded)
            ))
        let other = SupervisorJob(
            id: UUID(), kind: .restore, created: Date(), version: 1,
            state: .running, reference: nil, error: nil)
        XCTAssertThrowsError(
            try SupervisorRestoreJournal.requireClearForStartup(
                directory: fixture.root, completingRestore: other
            ))
        XCTAssertNoThrow(
            try SupervisorRestoreJournal.requireClearForStartup(
                directory: fixture.root, completingRestore: running
            ))
    }

    func testRestoreEnvironmentPreservesImageValuesAndReplacesOldRestoreID() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = ["PATH=/bin", "SUPERVISOR_RESTORE_JOB_ID=old", "HOME=/config"]
        XCTAssertEqual(MachaRuntime.restoreEnvironment(original, job: nil), original)
        let id = fixture.job.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        XCTAssertEqual(
            MachaRuntime.restoreEnvironment(original, job: fixture.restoreJob(state: .running)),
            ["PATH=/bin", "HOME=/config", "SUPERVISOR_RESTORE_JOB_ID=\(id)"])
    }

    @MainActor
    func testRuntimeRefusesToStartWithUnresolvedRestore() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let runtime = try MachaRuntime(directory: fixture.root)
        do {
            _ = try await runtime.start { _ in }
            XCTFail("Core started with an unresolved restore")
        } catch SupervisorRestoreJournalError.recoveryRequired {}
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "original")
    }

    func testInterruptedAbortResumesWithOriginalIntact() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.prepare(job: fixture.job)
        try fixture.markPhase("aborting")
        try FileManager.default.removeItem(at: fixture.candidate.appendingPathComponent("marker"))
        XCTAssertEqual(try journal.inspect(), .aborting(fixture.job))
        try journal.abort(job: fixture.restoreJob(state: .running))
        XCTAssertEqual(try journal.inspect(), .none)
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "original")
    }

    func testUnrecordedWorkspaceIsNotDeleted() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.root.appendingPathComponent("restore-journal.plist")
        var record = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
        record.removeValue(forKey: "parent")
        try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0).write(to: file)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        XCTAssertThrowsError(try journal.inspect())
        XCTAssertThrowsError(try journal.abort(job: fixture.restoreJob(state: .running)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.candidate.appendingPathComponent("marker").path))
        XCTAssertThrowsError(try SupervisorRestoreJournal.requireClearForStartup(directory: fixture.root))
    }

    func testFinalizationRejectsReplacedRetainedOriginal() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.prepare(job: fixture.job)
        try journal.commit(job: fixture.job)
        let displaced = fixture.parent.appendingPathComponent("displaced")
        try FileManager.default.moveItem(at: fixture.candidate, to: displaced)
        try FileManager.default.createDirectory(
            at: fixture.candidate, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try journal.finalize(job: fixture.restoreJob(state: .succeeded)))
        XCTAssertEqual(try String(contentsOf: displaced.appendingPathComponent("marker"), encoding: .utf8), "original")
        XCTAssertEqual(
            try String(contentsOf: fixture.live.appendingPathComponent("marker"), encoding: .utf8), "restored")
    }

    private struct Fixture {
        let job = UUID()
        let root: URL
        let live: URL
        let parent: URL
        let candidate: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            live = root.appendingPathComponent("config")
            parent = root.appendingPathComponent("restore-\(job.uuidString.lowercased())")
            candidate = parent.appendingPathComponent("candidate/homeassistant")
            for directory in [root, live, root.appendingPathComponent("ssl")] {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
            }
            try Data("original".utf8).write(to: live.appendingPathComponent("marker"))
            try SupervisorRestoreJournal(directory: root).begin(job: job)
            try FileManager.default.createDirectory(
                at: candidate, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(
                at: parent.appendingPathComponent("candidate/ssl"),
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try Data("restored".utf8).write(to: candidate.appendingPathComponent("marker"))
        }

        func restoreJob(state: SupervisorJob.State) -> SupervisorJob {
            SupervisorJob(
                id: job, kind: .restore, created: Date(), version: 1, state: state,
                reference: state == .succeeded ? "abcd1234" : nil, error: nil)
        }

        func markFinalizing() throws {
            try markPhase("finalizing")
        }

        func markPhase(_ phase: String) throws {
            let file = root.appendingPathComponent("restore-journal.plist")
            var record = try XCTUnwrap(
                PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
            record["phase"] = phase
            try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0).write(to: file)
        }
    }
}
