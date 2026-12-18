import Darwin
import Foundation
import XCTest
@testable import MachaCore

final class SupervisorRestoreCandidateTests: XCTestCase {
    func testPreservesDatabaseWalAndBackupsWithoutChangingOriginal() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try Data("database".utf8).write(to: fixture.config.appendingPathComponent("home-assistant_v2.db"))
        try Data("wal".utf8).write(to: fixture.config.appendingPathComponent("home-assistant_v2.db-wal"))
        let backups = fixture.config.appendingPathComponent("backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: false)
        try Data("backup".utf8).write(to: backups.appendingPathComponent("example.tar"))
        try FileManager.default.createSymbolicLink(atPath: backups.appendingPathComponent("link").path,
                                                   withDestinationPath: "../../outside")
        let outside = fixture.root.appendingPathComponent("outside")
        try Data("untouched".utf8).write(to: outside)

        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: fixture.job,
                                                                preserveDatabase: true).appendingPathComponent("homeassistant")
        XCTAssertEqual(try contents(candidate, "home-assistant_v2.db"), "database")
        XCTAssertEqual(try contents(candidate, "home-assistant_v2.db-wal"), "wal")
        XCTAssertEqual(try contents(candidate, "backups/example.tar"), "backup")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(
            atPath: candidate.appendingPathComponent("backups/link").path), "../../outside")
        try Data("changed".utf8).write(to: candidate.appendingPathComponent("home-assistant_v2.db"))
        try Data("changed".utf8).write(to: candidate.appendingPathComponent("backups/example.tar"))
        XCTAssertEqual(try contents(fixture.config, "home-assistant_v2.db"), "database")
        XCTAssertEqual(try contents(fixture.config, "backups/example.tar"), "backup")
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "untouched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.appendingPathComponent("configuration.yaml").path))
    }

    func testDatabaseCanBeRestoredFromArchiveInstead() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try Data("database".utf8).write(to: fixture.config.appendingPathComponent("home-assistant_v2.db"))
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: fixture.job,
                                                                preserveDatabase: false).appendingPathComponent("homeassistant")
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.appendingPathComponent("home-assistant_v2.db").path))
        XCTAssertEqual(try contents(fixture.config, "home-assistant_v2.db"), "database")
    }

    func testPreservesBackupsDirectorySymlinkWithoutFollowingIt() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let external = fixture.root.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        try Data("untouched".utf8).write(to: external.appendingPathComponent("original.tar"))
        try FileManager.default.createSymbolicLink(atPath: fixture.config.appendingPathComponent("backups").path,
                                                   withDestinationPath: "../external")
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: fixture.job,
                                                                preserveDatabase: true).appendingPathComponent("homeassistant")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(
            atPath: candidate.appendingPathComponent("backups").path), "../external")
        XCTAssertEqual(try String(contentsOf: external.appendingPathComponent("original.tar"),
                                  encoding: .utf8), "untouched")
    }

    func testRejectsUnresolvedRestoreAndUnsafeDatabaseLinks() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let instruction = fixture.config.appendingPathComponent(".HA_RESTORE")
        try Data("private".utf8).write(to: instruction)
        XCTAssertThrowsError(try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: fixture.job,
                                                                      preserveDatabase: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.parent.appendingPathComponent("candidate").path))
        try FileManager.default.removeItem(at: instruction)
        let outside = fixture.root.appendingPathComponent("outside")
        try Data("untouched".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: fixture.config.appendingPathComponent("home-assistant_v2.db"),
                                                   withDestinationURL: outside)
        XCTAssertThrowsError(try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: fixture.job,
                                                                      preserveDatabase: true))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.config.path))
    }

    func testRejectsSpecialFilesInPreservedBackups() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let backups = fixture.config.appendingPathComponent("backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: false)
        XCTAssertEqual(mkfifo(backups.appendingPathComponent("pipe").path, 0o600), 0)
        XCTAssertThrowsError(try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: fixture.job,
                                                                      preserveDatabase: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.config.path))
    }

    func testDoesNotOverwriteExistingRestoreWorkspace() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let candidate = try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: fixture.job,
                                                                preserveDatabase: true).appendingPathComponent("homeassistant")
        try Data("keep".utf8).write(to: candidate.appendingPathComponent("sentinel"))
        XCTAssertThrowsError(try SupervisorRestoreCandidate.prepare(directory: fixture.root, job: fixture.job,
                                                                      preserveDatabase: true))
        XCTAssertEqual(try contents(candidate, "sentinel"), "keep")
        XCTAssertEqual(try contents(fixture.config, "configuration.yaml"), "original")
    }

    private func contents(_ root: URL, _ name: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    private struct Fixture {
        let job = UUID()
        let root: URL
        let config: URL
        let parent: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            config = root.appendingPathComponent("config")
            parent = root.appendingPathComponent("restore-\(job.uuidString.lowercased())")
            for directory in [root, config, root.appendingPathComponent("ssl")] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            try Data("original".utf8).write(to: config.appendingPathComponent("configuration.yaml"))
            try SupervisorRestoreJournal(directory: root).begin(job: job)
        }
    }
}
