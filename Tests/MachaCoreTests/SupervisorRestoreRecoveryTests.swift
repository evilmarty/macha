import Darwin
import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorRestoreRecoveryTests: XCTestCase {
    func testInterruptedCandidateIsDiscardedAndJobFails() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var jobs: SupervisorJobs? = try SupervisorJobs(directory: fixture.jobs)
        let job = try await XCTUnwrap(jobs).start(.restore)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.begin(job: job.id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: job.id,
                                                                preserveDatabase: false)
        try Data("secret".utf8).write(to: candidate.appendingPathComponent("homeassistant/.HA_RESTORE"))
        jobs = nil
        let reopened = try SupervisorJobs(directory: fixture.jobs)
        let result = try await SupervisorRestoreRecovery.reconcile(journal: journal, jobs: reopened) {}
        XCTAssertEqual(result, .ready)
        XCTAssertEqual(try journal.inspect(), .none)
        let completed = try await reopened.get(job.id)
        XCTAssertEqual(completed?.state, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
        XCTAssertEqual(try String(contentsOf: fixture.config.appendingPathComponent("marker"), encoding: .utf8), "original")
    }

    func testSwappedRestoreWaitsForCoreRestartBeforeSuccess() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var jobs: SupervisorJobs? = try SupervisorJobs(directory: fixture.jobs)
        let job = try await XCTUnwrap(jobs).start(.restore)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.begin(job: job.id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: job.id,
                                                                preserveDatabase: false)
        try Data("restored".utf8).write(to: candidate.appendingPathComponent("homeassistant/marker"))
        try journal.prepare(job: job.id)
        try journal.commit(job: job.id)
        jobs = nil
        let reopened = try SupervisorJobs(directory: fixture.jobs)
        let result = try await SupervisorRestoreRecovery.reconcile(journal: journal, jobs: reopened) {}
        XCTAssertEqual(result, .resumeRestoredCore(job))
        XCTAssertEqual(try journal.inspect(), .swapped(job.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.path))
        let current = try await reopened.get(job.id)
        XCTAssertEqual(current?.state, .running)
    }

    func testInterruptedBetweenSwapsFinishesBeforeCoreStarts() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let ssl = fixture.root.appendingPathComponent("ssl")
        try Data("old ssl".utf8).write(to: ssl.appendingPathComponent("certificate"))
        var jobs: SupervisorJobs? = try SupervisorJobs(directory: fixture.jobs)
        let job = try await XCTUnwrap(jobs).start(.restore)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.begin(job: job.id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: job.id,
                                                                preserveDatabase: false)
        try Data("restored".utf8).write(to: candidate.appendingPathComponent("homeassistant/marker"))
        try Data("new ssl".utf8).write(to: candidate.appendingPathComponent(".macha-ssl/certificate"))
        try journal.prepare(job: job.id)
        XCTAssertEqual(renameatx_np(AT_FDCWD, fixture.config.path, AT_FDCWD,
                                    candidate.appendingPathComponent("homeassistant").path, UInt32(RENAME_SWAP)), 0)
        XCTAssertEqual(try journal.inspect(), .committing(job.id))
        XCTAssertThrowsError(try SupervisorRestoreJournal.requireClearForStartup(directory: fixture.root))
        XCTAssertThrowsError(try SupervisorRestoreJournal.requireClearForStartup(
            directory: fixture.root, completingRestore: job
        ))
        jobs = nil
        let reopened = try SupervisorJobs(directory: fixture.jobs)
        let result = try await SupervisorRestoreRecovery.reconcile(journal: journal, jobs: reopened) {}
        XCTAssertEqual(result, .resumeRestoredCore(job))
        XCTAssertEqual(try journal.inspect(), .swapped(job.id))
        XCTAssertEqual(try String(contentsOf: fixture.config.appendingPathComponent("marker"), encoding: .utf8), "restored")
        XCTAssertEqual(try String(contentsOf: ssl.appendingPathComponent("certificate"), encoding: .utf8), "new ssl")
        XCTAssertEqual(try String(contentsOf: candidate.appendingPathComponent(".macha-ssl/certificate"),
                                  encoding: .utf8), "old ssl")
    }

    func testReplacedSSLAfterFirstSwapBlocksRecovery() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let jobs = try SupervisorJobs(directory: fixture.jobs)
        let job = try await jobs.start(.restore)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.begin(job: job.id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: job.id,
                                                                preserveDatabase: false)
        try journal.prepare(job: job.id)
        XCTAssertEqual(renameatx_np(AT_FDCWD, fixture.config.path, AT_FDCWD,
                                    candidate.appendingPathComponent("homeassistant").path, UInt32(RENAME_SWAP)), 0)
        let ssl = fixture.root.appendingPathComponent("ssl")
        try FileManager.default.moveItem(at: ssl, to: fixture.root.appendingPathComponent("displaced-ssl"))
        try FileManager.default.createDirectory(at: ssl, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try journal.inspect())
        XCTAssertThrowsError(try journal.commit(job: job.id))
        XCTAssertThrowsError(try SupervisorRestoreJournal.requireClearForStartup(directory: fixture.root))
    }

    func testCompletedRestoreFinalizesAfterReopening() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var jobs: SupervisorJobs? = try SupervisorJobs(directory: fixture.jobs)
        let job = try await XCTUnwrap(jobs).start(.restore)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.begin(job: job.id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: job.id,
                                                                preserveDatabase: false)
        try Data("restored".utf8).write(to: candidate.appendingPathComponent("homeassistant/marker"))
        try journal.prepare(job: job.id)
        try journal.commit(job: job.id)
        _ = try await XCTUnwrap(jobs).succeedRestore(job.id)
        jobs = nil
        let reopened = try SupervisorJobs(directory: fixture.jobs)
        let result = try await SupervisorRestoreRecovery.reconcile(journal: journal, jobs: reopened) {}
        XCTAssertEqual(result, .ready)
        XCTAssertEqual(try journal.inspect(), .none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
        XCTAssertEqual(try String(contentsOf: fixture.config.appendingPathComponent("marker"), encoding: .utf8), "restored")
    }

    func testFinalizationRecoveryReleasesJobSlot() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let jobs = try SupervisorJobs(directory: fixture.jobs)
        let job = try await jobs.start(.restore)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.begin(job: job.id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: job.id,
                                                                preserveDatabase: false)
        try Data("restored".utf8).write(to: candidate.appendingPathComponent("homeassistant/marker"))
        try journal.prepare(job: job.id)
        try journal.commit(job: job.id)
        _ = try await jobs.succeedRestoreForFinalization(job.id)
        try await jobs.requireFinalizationRecovery(job.id)
        let result = try await SupervisorRestoreRecovery.reconcile(journal: journal, jobs: jobs) {}
        XCTAssertEqual(result, .ready)
        XCTAssertEqual(try journal.inspect(), .none)
        _ = try await jobs.start(.backup)
    }

    func testCompletedCleanupReleasesInterruptedJobSlot() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let jobs = try SupervisorJobs(directory: fixture.jobs)
        let job = try await jobs.start(.restore)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.begin(job: job.id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: job.id,
                                                                preserveDatabase: false)
        try Data("restored".utf8).write(to: candidate.appendingPathComponent("homeassistant/marker"))
        try journal.prepare(job: job.id)
        try journal.commit(job: job.id)
        let completed = try await jobs.succeedRestoreForFinalization(job.id)
        try journal.finalize(job: completed)
        try await jobs.requireFinalizationRecovery(job.id)
        let result = try await SupervisorRestoreRecovery.reconcile(journal: journal, jobs: jobs) {}
        XCTAssertEqual(result, .ready)
        _ = try await jobs.start(.backup)
    }

    func testUnverifiedGuestAndMismatchedJobBlockCleanup() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let jobs = try SupervisorJobs(directory: fixture.jobs)
        let job = try await jobs.start(.restore)
        let journal = SupervisorRestoreJournal(directory: fixture.root)
        try journal.begin(job: job.id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: job.id,
                                                                preserveDatabase: false)
        do {
            _ = try await SupervisorRestoreRecovery.reconcile(journal: journal, jobs: jobs) {
                throw SupervisorRestoreJournalError.recoveryRequired
            }
            XCTFail("Unverified guest was accepted")
        } catch SupervisorRestoreJournalError.recoveryRequired {}
        do {
            _ = try await SupervisorRestoreRecovery.reconcile(journal: journal, jobs: jobs) {}
            XCTFail("Active job was treated as interrupted")
        } catch SupervisorJobError.recoveryRequired {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.path))
        XCTAssertEqual(try journal.inspect(), .building(job.id))
    }

    private struct Fixture {
        let root: URL
        let config: URL
        let jobs: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            config = root.appendingPathComponent("config")
            jobs = root.appendingPathComponent("jobs")
            for directory in [root, config, root.appendingPathComponent("ssl"), jobs] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            try Data("original".utf8).write(to: config.appendingPathComponent("marker"))
        }
    }
}
