import CBackupArchive
import Darwin
import Foundation
import XCTest
@testable import MachaCore

final class BackupArchiveCreatorTests: XCTestCase {
    func testCreatesPlainAndEncryptedArchives() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try directory(root, "source")
        let ssl = try directory(root, "ssl")
        try Data("configuration".utf8).write(to: source.appendingPathComponent("configuration.yaml"))
        try Data("certificate".utf8).write(to: ssl.appendingPathComponent("cert.pem"))
        for password in [nil, "", "test-密碼"] as [String?] {
            let work = try directory(root, UUID().uuidString)
            try BackupArchiveCreator.create(workspace: work, source: source, ssl: ssl,
                                            request: request(password: password), maximumBytes: 10_000_000)
            let seal = try SupervisorRestorePipeline.seal(work, maximumBytes: 10_000_000)
            let result = try BackupArchiveValidator.validate(workspace: work, seal: seal,
                                                              password: password, maxEntries: 100, maxBytes: 10_000)
            XCTAssertEqual(result.slug, "12345678")
            XCTAssertEqual(result.size, 24)
            XCTAssertTrue(result.sslPresent)
        }
    }

    func testRejectsUnsafeLinksAndCleansPartialOutput() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try directory(root, "source")
        let ssl = try directory(root, "ssl")
        let work = try directory(root, "work")
        let link = source.appendingPathComponent("link")
        for target in ["/etc/passwd", "../outside", "missing", "."] {
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
            XCTAssertThrowsError(try BackupArchiveCreator.create(workspace: work, source: source, ssl: ssl,
                                                                  request: request(), maximumBytes: 10_000_000))
            XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("archive.tar").path))
            try FileManager.default.removeItem(at: link)
        }
        try Data("fixture".utf8).write(to: source.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "file")
        try BackupArchiveCreator.create(workspace: work, source: source, ssl: ssl,
                                        request: request(), maximumBytes: 10_000_000)
        let seal = try SupervisorRestorePipeline.seal(work, maximumBytes: 10_000_000)
        XCTAssertNoThrow(try BackupArchiveValidator.validate(workspace: work, seal: seal, password: nil,
                                                             maxEntries: 100, maxBytes: 10_000))
    }

    func testLimitAndExistingOutput() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try directory(root, "source")
        let ssl = try directory(root, "ssl")
        let work = try directory(root, "work")
        XCTAssertThrowsError(try BackupArchiveCreator.create(workspace: work, source: source, ssl: ssl,
                                                              request: request(), maximumBytes: 600))
        let output = work.appendingPathComponent("archive.tar")
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        try Data("existing".utf8).write(to: output)
        XCTAssertThrowsError(try BackupArchiveCreator.create(workspace: work, source: source, ssl: ssl,
                                                              request: request(), maximumBytes: 10_000))
        XCTAssertEqual(try Data(contentsOf: output), Data("existing".utf8))
    }

    func testHomeAssistantExclusionsAndSeparateSSL() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try directory(root, "source")
        let ssl = try directory(root, "ssl")
        let work = try directory(root, "work")
        let nested = try directory(source, "nested")
        let cache = try directory(nested, "__pycache__")
        let backups = try directory(source, "backups")
        let internalSSL = try directory(source, ".macha-ssl")
        for path in ["home-assistant_v2.db", "home-assistant_v2.db-wal", "home-assistant_v2.db-shm",
                     "home-assistant.log", "home-assistant.log.1", ".HA_RESTORE", ".DS_Store"] {
            try Data(repeating: 1, count: 100).write(to: source.appendingPathComponent(path))
        }
        try Data(repeating: 1, count: 100).write(to: cache.appendingPathComponent("module.pyc"))
        try Data(repeating: 1, count: 100).write(to: nested.appendingPathComponent(".DS_Store"))
        try Data(repeating: 1, count: 100).write(to: backups.appendingPathComponent("saved.tar"))
        try Data(repeating: 1, count: 100).write(to: internalSSL.appendingPathComponent("ignored.pem"))
        try Data("keep".utf8).write(to: nested.appendingPathComponent("nested.log"))
        try Data("ssl".utf8).write(to: ssl.appendingPathComponent("cert.pem"))
        try BackupArchiveCreator.create(workspace: work, source: source, ssl: ssl,
                                        request: request(), maximumBytes: 10_000_000)
        let seal = try SupervisorRestorePipeline.seal(work, maximumBytes: 10_000_000)
        let result = try BackupArchiveValidator.validate(workspace: work, seal: seal, password: nil,
                                                          maxEntries: 100, maxBytes: 10_000)
        XCTAssertEqual(result.size, 7)
        XCTAssertFalse(result.databasePresent)
        let withDatabase = try directory(root, "with-database")
        try BackupArchiveCreator.create(workspace: withDatabase, source: source, ssl: ssl,
                                        request: request(includeDatabase: true), maximumBytes: 10_000_000)
        let secondSeal = try SupervisorRestorePipeline.seal(withDatabase, maximumBytes: 10_000_000)
        let included = try BackupArchiveValidator.validate(workspace: withDatabase, seal: secondSeal, password: nil,
                                                            maxEntries: 100, maxBytes: 10_000)
        XCTAssertEqual(included.size, 207)
        XCTAssertTrue(included.databasePresent)
    }

    func testRejectsOverlappingDirectories() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try directory(root, "source")
        let work = try directory(source, "work")
        let ssl = try directory(root, "ssl")
        XCTAssertThrowsError(try BackupArchiveCreator.create(workspace: work, source: source, ssl: ssl,
                                                              request: request(), maximumBytes: 10_000_000))
        let separateWork = try directory(root, "work")
        XCTAssertThrowsError(try BackupArchiveCreator.create(workspace: separateWork, source: source, ssl: work,
                                                              request: request(), maximumBytes: 10_000_000))
    }

    func testLargeOuterMemberHeaders() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("header.tar")
        for size: UInt64 in [0o77777777777, 0o100000000000, 32 * 1024 * 1024 * 1024] {
            let header = try BackupArchiveCreator.Output(fd: -1, limit: 0).header(name: "./homeassistant.tar.gz",
                                                                                  size: size)
            try header.write(to: path)
            let fd = open(path.path, O_RDONLY | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            let reader = try XCTUnwrap(archive_read_new())
            defer { _ = archive_read_free(reader) }
            XCTAssertEqual(archive_read_support_format_tar(reader), 0)
            XCTAssertEqual(archive_read_open_fd(reader, fd, 512), 0)
            var entry: OpaquePointer?
            XCTAssertEqual(archive_read_next_header(reader, &entry), 0)
            XCTAssertEqual(archive_entry_size(try XCTUnwrap(entry)), Int64(size))
        }
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return root
    }

    private func directory(_ root: URL, _ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func request(password: String? = nil, includeDatabase: Bool = false) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "name": "Fixture", "slug": "12345678", "date": "2026-01-01T00:00:00+00:00",
            "extra": [:] as [String: String], "password": password as Any? ?? NSNull(),
            "include_database": includeDatabase, "include_ssl": true
        ])
    }
}
