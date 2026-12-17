import Foundation
import XCTest
@testable import MachaCore

final class SupervisorUploadFileTests: XCTestCase {
    func testPrivateStagingIsSealedReadAndRemoved() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = try SupervisorUploadDirectory(directory: directory)
        var upload: SupervisorUploadFile? = try root.create()
        XCTAssertThrowsError(try upload?.openForReading())
        try upload?.write(Data("synthetic archive".utf8))
        try upload?.seal()
        XCTAssertThrowsError(try upload?.write(Data("late".utf8)))
        let reader = try XCTUnwrap(upload?.openForReading())
        XCTAssertEqual(try reader.readToEnd(), Data("synthetic archive".utf8))
        try reader.close()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let attributes = try FileManager.default.attributesOfItem(atPath: try XCTUnwrap(files.first).path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        upload = nil
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testRefusesInsecureDirectoryAndReplacedStagingFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try SupervisorUploadDirectory(directory: directory))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let root = try SupervisorUploadDirectory(directory: directory)
        var upload: SupervisorUploadFile? = try root.create()
        try upload?.write(Data("synthetic".utf8))
        let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: directory.path).first)
        let path = directory.appendingPathComponent(name)
        let displaced = directory.appendingPathComponent("displaced")
        try FileManager.default.moveItem(at: path, to: displaced)
        try Data("other".utf8).write(to: path)
        XCTAssertThrowsError(try upload?.seal())
        upload = nil
        XCTAssertEqual(try Data(contentsOf: path), Data("other".utf8))
    }

    func testReclaimsOrphanedUploadOnlyWithExclusiveDirectoryLock() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let orphan = directory.appendingPathComponent(".upload-\(UUID().uuidString.lowercased()).tmp")
        try Data("interrupted upload".utf8).write(to: orphan)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: orphan.path)
        let unrelated = directory.appendingPathComponent("unrelated")
        try Data("keep".utf8).write(to: unrelated)
        let root = try SupervisorUploadDirectory(directory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertThrowsError(try SupervisorUploadDirectory(directory: directory)) { error in
            guard case SupervisorUploadFileError.inUse = error else {
                return XCTFail("Expected upload directory lock")
            }
        }
        withExtendedLifetime(root) {}
    }

    func testRefusesSuspiciousOrphanWithoutFollowingSymlinks() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("target")
        try Data("keep".utf8).write(to: target)
        let orphan = directory.appendingPathComponent(".upload-\(UUID().uuidString.lowercased()).tmp")
        try FileManager.default.createSymbolicLink(at: orphan, withDestinationURL: target)
        XCTAssertThrowsError(try SupervisorUploadDirectory(directory: directory))
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }
}
