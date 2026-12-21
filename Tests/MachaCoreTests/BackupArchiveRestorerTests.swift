import Darwin
import Foundation
import XCTest

@testable import MachaCore

final class BackupArchiveRestorerTests: XCTestCase {
    func testRestoresPlainAndEncryptedArchivesWithSSLAndUnicodeAndSymlinks() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try directory(root, "source")
        let ssl = try directory(root, "ssl")
        let nested = try directory(source, "nested")
        try Data("default_config:\n".utf8).write(to: source.appendingPathComponent("configuration.yaml"))
        var state: UInt32 = 0x1234_5678
        let large = Data(
            (0..<1_100_000).map { _ in
                state ^= state << 13
                state ^= state >> 17
                state ^= state << 5
                return UInt8(truncatingIfNeeded: state)
            })
        let unicodeFile = source.appendingPathComponent("fixture-密碼.bin")
        try large.write(to: unicodeFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: unicodeFile.path)
        let nestedFile = nested.appendingPathComponent("secret.txt")
        try Data("nested".utf8).write(to: nestedFile)
        try FileManager.default.createSymbolicLink(
            atPath: nested.appendingPathComponent("link.txt").path,
            withDestinationPath: "secret.txt"
        )
        try Data("restored cert".utf8).write(to: ssl.appendingPathComponent("cert.pem"))

        for (label, password) in [("plain", nil), ("encrypted", "test-密碼")] as [(String, String?)] {
            let work = try directory(root, "work-\(label)")
            let request = try archiveRequest(password: password, includeDatabase: false, includeSSL: true)
            try BackupArchiveCreator.create(
                workspace: work, source: source, ssl: ssl,
                request: request, maximumBytes: 32 * 1024 * 1024)
            let seal = try SupervisorRestorePipeline.seal(work, maximumBytes: 32 * 1024 * 1024)
            let candidate = try makeCandidate(in: root, name: "restore-\(label)")
            let originalSSL = try directory(root, "original-ssl-\(label)")
            try Data("old cert".utf8).write(to: originalSSL.appendingPathComponent("cert.pem"))

            try BackupArchiveRestorer.restore(
                workspace: work, seal: seal, candidate: candidate, sslSource: originalSSL,
                password: password, restoreDatabase: false, restoreSSL: true,
                maxEntries: 1000, maxBytes: 4_000_000
            )

            let ha = candidate.appendingPathComponent("homeassistant")
            XCTAssertEqual(
                try Data(contentsOf: ha.appendingPathComponent("configuration.yaml")),
                Data("default_config:\n".utf8))
            XCTAssertEqual(try Data(contentsOf: ha.appendingPathComponent("fixture-密碼.bin")), large)
            let attrs = try FileManager.default.attributesOfItem(
                atPath: ha.appendingPathComponent("fixture-密碼.bin").path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o640)
            XCTAssertEqual(
                try FileManager.default.destinationOfSymbolicLink(
                    atPath: ha.appendingPathComponent("nested/link.txt").path), "secret.txt")
            XCTAssertEqual(
                try Data(contentsOf: candidate.appendingPathComponent("ssl/cert.pem")),
                Data("restored cert".utf8))
            XCTAssertEqual(
                try Data(contentsOf: originalSSL.appendingPathComponent("cert.pem")),
                Data("old cert".utf8))
        }
    }

    func testPreservesDatabaseAndOriginalSSLAndBackupsWhenNotRestoringThem() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try directory(root, "source")
        let ssl = try directory(root, "ssl")
        let sourceBackups = try directory(source, "backups")
        try Data("from archive".utf8).write(to: source.appendingPathComponent("configuration.yaml"))
        try Data("archive db".utf8).write(to: source.appendingPathComponent("home-assistant_v2.db"))
        try Data("archive wal".utf8).write(to: source.appendingPathComponent("home-assistant_v2.db-wal"))
        try Data("archive note".utf8).write(to: sourceBackups.appendingPathComponent("note.txt"))
        try Data("archive ssl".utf8).write(to: ssl.appendingPathComponent("cert.pem"))

        let work = try directory(root, "work")
        try BackupArchiveCreator.create(
            workspace: work, source: source, ssl: ssl,
            request: try archiveRequest(password: nil, includeDatabase: true, includeSSL: true),
            maximumBytes: 32 * 1024 * 1024)
        let seal = try SupervisorRestorePipeline.seal(work, maximumBytes: 32 * 1024 * 1024)

        let candidate = try makeCandidate(in: root, name: "restore-preserve")
        let ha = candidate.appendingPathComponent("homeassistant")
        try Data("live db".utf8).write(to: ha.appendingPathComponent("home-assistant_v2.db"))
        try Data("live wal".utf8).write(to: ha.appendingPathComponent("home-assistant_v2.db-wal"))
        let preservedBackups = try directory(ha, "backups")
        try Data("live backup".utf8).write(to: preservedBackups.appendingPathComponent("existing.tar"))

        let originalSSL = try directory(root, "original-ssl")
        try Data("live cert".utf8).write(to: originalSSL.appendingPathComponent("cert.pem"))
        try FileManager.default.createSymbolicLink(
            atPath: originalSSL.appendingPathComponent("current.pem").path,
            withDestinationPath: "cert.pem"
        )

        try BackupArchiveRestorer.restore(
            workspace: work, seal: seal, candidate: candidate, sslSource: originalSSL,
            password: nil, restoreDatabase: false, restoreSSL: false,
            maxEntries: 1000, maxBytes: 4_000_000
        )

        XCTAssertEqual(
            try Data(contentsOf: ha.appendingPathComponent("configuration.yaml")),
            Data("from archive".utf8))
        XCTAssertEqual(
            try Data(contentsOf: ha.appendingPathComponent("home-assistant_v2.db")),
            Data("live db".utf8))
        XCTAssertEqual(
            try Data(contentsOf: ha.appendingPathComponent("home-assistant_v2.db-wal")),
            Data("live wal".utf8))
        XCTAssertEqual(
            try Data(contentsOf: ha.appendingPathComponent("backups/existing.tar")),
            Data("live backup".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ha.appendingPathComponent("backups/note.txt").path))
        XCTAssertEqual(
            try Data(contentsOf: candidate.appendingPathComponent("ssl/cert.pem")),
            Data("live cert".utf8))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(
                atPath: candidate.appendingPathComponent("ssl/current.pem").path), "cert.pem")
    }

    func testRestoresDatabaseWhenRequested() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try directory(root, "source")
        let ssl = try directory(root, "ssl")
        try Data("archive db".utf8).write(to: source.appendingPathComponent("home-assistant_v2.db"))
        let work = try directory(root, "work")
        try BackupArchiveCreator.create(
            workspace: work, source: source, ssl: ssl,
            request: try archiveRequest(password: nil, includeDatabase: true, includeSSL: false),
            maximumBytes: 32 * 1024 * 1024)
        let seal = try SupervisorRestorePipeline.seal(work, maximumBytes: 32 * 1024 * 1024)
        let candidate = try makeCandidate(in: root, name: "restore-db")

        try BackupArchiveRestorer.restore(
            workspace: work, seal: seal, candidate: candidate, sslSource: ssl,
            password: nil, restoreDatabase: true, restoreSSL: false,
            maxEntries: 1000, maxBytes: 4_000_000
        )

        XCTAssertEqual(
            try Data(contentsOf: candidate.appendingPathComponent("homeassistant/home-assistant_v2.db")),
            Data("archive db".utf8))
    }

    func testRejectsTamperedSealInvalidDirectoriesAndNonEmptySSLTarget() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try directory(root, "source")
        let ssl = try directory(root, "ssl")
        try Data("default_config:\n".utf8).write(to: source.appendingPathComponent("configuration.yaml"))
        let work = try directory(root, "work")
        try BackupArchiveCreator.create(
            workspace: work, source: source, ssl: ssl,
            request: try archiveRequest(password: "secret", includeDatabase: false, includeSSL: false),
            maximumBytes: 32 * 1024 * 1024)
        let seal = try SupervisorRestorePipeline.seal(work, maximumBytes: 32 * 1024 * 1024)

        let nonEmptySSL = try makeCandidate(in: root, name: "nonempty-ssl")
        try Data("leftover".utf8).write(to: nonEmptySSL.appendingPathComponent("ssl/leftover"))
        XCTAssertThrowsError(
            try BackupArchiveRestorer.restore(
                workspace: work, seal: seal, candidate: nonEmptySSL, sslSource: ssl,
                password: "secret", restoreDatabase: false, restoreSSL: false,
                maxEntries: 1000, maxBytes: 4_000_000
            ))

        let wrongPassword = try makeCandidate(in: root, name: "wrong-password")
        XCTAssertThrowsError(
            try BackupArchiveRestorer.restore(
                workspace: work, seal: seal, candidate: wrongPassword, sslSource: ssl,
                password: "wrong", restoreDatabase: false, restoreSSL: false,
                maxEntries: 1000, maxBytes: 4_000_000
            ))

        let withReserved = try makeCandidate(in: root, name: "reserved")
        try Data("existing".utf8).write(to: withReserved.appendingPathComponent("homeassistant/.HA_RESTORE_RESULT"))
        XCTAssertThrowsError(
            try BackupArchiveRestorer.restore(
                workspace: work, seal: seal, candidate: withReserved, sslSource: ssl,
                password: "secret", restoreDatabase: false, restoreSSL: false,
                maxEntries: 1000, maxBytes: 4_000_000
            ))

        let nonPrivate = try makeCandidate(in: root, name: "nonprivate")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nonPrivate.path)
        XCTAssertThrowsError(
            try BackupArchiveRestorer.restore(
                workspace: work, seal: seal, candidate: nonPrivate, sslSource: ssl,
                password: "secret", restoreDatabase: false, restoreSSL: false,
                maxEntries: 1000, maxBytes: 4_000_000
            ))

        let tampered = try makeCandidate(in: root, name: "tampered")
        try Data("tampered".utf8).write(to: work.appendingPathComponent("archive.tar"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: work.appendingPathComponent("archive.tar").path)
        XCTAssertThrowsError(
            try BackupArchiveRestorer.restore(
                workspace: work, seal: seal, candidate: tampered, sslSource: ssl,
                password: "secret", restoreDatabase: false, restoreSSL: false,
                maxEntries: 1000, maxBytes: 4_000_000
            ))
    }

    func testFullJournalCommitWithHostRestore() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = try directory(root, "config")
        let ssl = try directory(root, "ssl")
        try Data("old config".utf8).write(to: config.appendingPathComponent("configuration.yaml"))
        try Data("old ssl".utf8).write(to: ssl.appendingPathComponent("cert.pem"))

        let backupSource = try directory(root, "backup-source")
        let backupSSL = try directory(root, "backup-ssl")
        try Data("new config".utf8).write(to: backupSource.appendingPathComponent("configuration.yaml"))
        try Data("new ssl".utf8).write(to: backupSSL.appendingPathComponent("cert.pem"))
        let work = try directory(root, "work")
        try BackupArchiveCreator.create(
            workspace: work, source: backupSource, ssl: backupSSL,
            request: try archiveRequest(password: nil, includeDatabase: false, includeSSL: true),
            maximumBytes: 32 * 1024 * 1024)
        let seal = try SupervisorRestorePipeline.seal(work, maximumBytes: 32 * 1024 * 1024)

        let job = UUID()
        let journal = SupervisorRestoreJournal(directory: root)
        try journal.begin(job: job)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: root, job: job, preserveDatabase: true)
        try BackupArchiveRestorer.restore(
            workspace: work, seal: seal, candidate: candidate, sslSource: ssl,
            password: nil, restoreDatabase: false, restoreSSL: true,
            maxEntries: 1000, maxBytes: 4_000_000
        )
        try journal.prepare(job: job)
        try journal.commit(job: job)

        XCTAssertEqual(
            try Data(contentsOf: config.appendingPathComponent("configuration.yaml")),
            Data("new config".utf8))
        XCTAssertEqual(
            try Data(contentsOf: ssl.appendingPathComponent("cert.pem")),
            Data("new ssl".utf8))
        XCTAssertEqual(
            try Data(contentsOf: candidate.appendingPathComponent("homeassistant/configuration.yaml")),
            Data("old config".utf8))
        XCTAssertEqual(
            try Data(contentsOf: candidate.appendingPathComponent("ssl/cert.pem")),
            Data("old ssl".utf8))
    }

    private func archiveRequest(password: String?, includeDatabase: Bool, includeSSL: Bool) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "name": "Fixture", "slug": "12345678", "date": "2026-01-01T00:00:00+00:00",
            "extra": [:] as [String: String], "password": password as Any? ?? NSNull(),
            "include_database": includeDatabase, "include_ssl": includeSSL,
        ])
    }

    private func makeCandidate(in root: URL, name: String) throws -> URL {
        let parent = try directory(root, name)
        let candidate = try directory(parent, "candidate")
        _ = try directory(candidate, "homeassistant")
        _ = try directory(candidate, "ssl")
        return candidate
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return root
    }

    private func directory(_ parent: URL, _ name: String) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return url
    }
}
