import Foundation
import XCTest
@testable import MachaCore

final class SupervisorAppDataTests: XCTestCase {
    func testAppDataIsSeparateAndSurvivesOptionsUpdates() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SupervisorAppData(directory: directory)
        let first = record("core_first", options: #"{"enabled":true}"#)
        let second = record("core_second", options: "{}")
        let firstPath = try storage.prepare(first)
        let secondPath = try storage.prepare(second)
        XCTAssertNotEqual(firstPath, secondPath)
        let persistentFile = firstPath.appendingPathComponent("persistent")
        try Data("saved".utf8).write(to: persistentFile)
        let updated = record("core_first", options: #"{"enabled":false}"#)
        _ = try storage.prepare(updated)
        XCTAssertEqual(try Data(contentsOf: persistentFile), Data("saved".utf8))
        XCTAssertEqual(try Data(contentsOf: firstPath.appendingPathComponent("options.json")), updated.options)
        XCTAssertEqual(try Data(contentsOf: secondPath.appendingPathComponent("options.json")), second.options)
    }

    func testRejectsAppDataDirectorySymlink() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SupervisorAppData(directory: directory)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("core_test").path,
                                                   withDestinationPath: "/tmp")
        XCTAssertThrowsError(try storage.prepare(record("core_test", options: "{}")))
    }

    func testVolumeIsReusedAndRejectsSymlinks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SupervisorAppData(directory: directory)
        let app = try storage.prepare(record("core_test", options: "{}"))
        let volume = try SupervisorAppData.volume(in: app)
        let before = try FileManager.default.attributesOfItem(atPath: volume.path)
        XCTAssertEqual(try SupervisorAppData.volume(in: app), volume)
        let after = try FileManager.default.attributesOfItem(atPath: volume.path)
        XCTAssertEqual(before[.systemFileNumber] as? NSNumber, after[.systemFileNumber] as? NSNumber)

        let other = try storage.prepare(record("core_other", options: "{}"))
        try FileManager.default.createSymbolicLink(atPath: other.appendingPathComponent("data.ext4").path,
                                                   withDestinationPath: volume.path)
        XCTAssertThrowsError(try SupervisorAppData.volume(in: other))
    }

    private func record(_ slug: String, options: String) -> SupervisorAppRecord {
        SupervisorAppRecord(slug: slug, image: "ghcr.io/example/app:1",
                            imageDigest: "sha256:" + String(repeating: "a", count: 64), version: "1",
                            options: Data(options.utf8), state: .stopped)
    }
}
