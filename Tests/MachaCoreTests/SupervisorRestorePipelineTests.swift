import Foundation
import XCTest
@testable import MachaCore

final class SupervisorRestorePipelineTests: XCTestCase {
    func testBackupValidationRequestRetainsPasswordAndLimits() throws {
        for password in [nil, "", "test-密碼"] as [String?] {
            let input = try SupervisorRestorePipeline.validationInput(password: password, maxEntries: 23, maxBytes: 456)
            let decoded = try JSONDecoder().decode(SupervisorRestorePipeline.ValidationRequest.self, from: input)
            XCTAssertEqual(decoded.password, password)
            XCTAssertEqual(decoded.maxEntries, 23)
            XCTAssertEqual(decoded.maxBytes, 456)
        }
    }

    func testSealDetectsChangedContentsAndReplacedArchive() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = directory.appendingPathComponent("archive.tar")
        try Data("original".utf8).write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        let original = try SupervisorRestorePipeline.seal(directory, maximumBytes: 100)
        try Data("modified".utf8).write(to: archive)
        let modified = try SupervisorRestorePipeline.seal(directory, maximumBytes: 100)
        XCTAssertNotEqual(modified, original)
        try Data("original".utf8).write(to: archive, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        XCTAssertNotEqual(try SupervisorRestorePipeline.seal(directory, maximumBytes: 100), original)
    }

    func testSealRejectsOversizeNonprivateAndSymlinkArchives() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = directory.appendingPathComponent("archive.tar")
        try Data("content".utf8).write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        XCTAssertThrowsError(try SupervisorRestorePipeline.seal(directory, maximumBytes: 1))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: archive.path)
        XCTAssertThrowsError(try SupervisorRestorePipeline.seal(directory, maximumBytes: 100))
        try FileManager.default.removeItem(at: archive)
        let other = directory.appendingPathComponent("other")
        try Data("keep".utf8).write(to: other)
        try FileManager.default.createSymbolicLink(at: archive, withDestinationURL: other)
        XCTAssertThrowsError(try SupervisorRestorePipeline.seal(directory, maximumBytes: 100))
        XCTAssertEqual(try Data(contentsOf: other), Data("keep".utf8))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }
}
