import Foundation
import XCTest
@testable import MachaCore

private final class LogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(value)
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class LogStoreTests: XCTestCase {
    func testOutputForwardingPreservesLinesAcrossWritesAndFlushes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = LogCollector()
        let store = try LogStore(directory: directory, output: output.append, fileOutput: { _ in },
                                 fileError: { _ in }, followFile: false)
        try store.write(Data([0x63, 0x61, 0x66, 0xC3]))
        try store.write(Data([0xA9, 0x0A, 0x70, 0x61, 0x72, 0x74]))
        XCTAssertEqual(output.values, ["café"])
        try store.close()
        XCTAssertEqual(output.values, ["café", "part"])
        XCTAssertEqual(try store.read(), "café\npart")
    }

    func testLongOutputIsBoundedWithoutBreakingUTF8() throws {
        let output = LogCollector()
        let lines = LogLineBuffer(emit: output.append)
        let message = String(repeating: "a", count: 767) + "é" + "z"
        lines.append(Data((message + "\n").utf8))
        XCTAssertEqual(output.values.joined(), message)
        XCTAssertEqual(output.values.count, 2)
    }

    func testFileFollowerHandlesCreationTruncationAndReplacement() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("home-assistant.log")
        let output = LogCollector()
        let follower = FileLogFollower(url: file, emit: output.append, reportError: { _ in })
        try follower.poll()
        try Data("first\npar".utf8).write(to: file)
        try follower.poll()
        XCTAssertEqual(output.values, ["first"])
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("tial\n".utf8))
        try handle.close()
        try follower.poll()
        XCTAssertEqual(output.values, ["first", "partial"])

        let truncate = try FileHandle(forWritingTo: file)
        try truncate.truncate(atOffset: 0)
        try truncate.write(contentsOf: Data("new\n".utf8))
        try truncate.close()
        try follower.poll()
        XCTAssertEqual(output.values, ["first", "partial", "new"])

        try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent("rotated.log"))
        try Data("rotated\n".utf8).write(to: file)
        try follower.poll()
        XCTAssertEqual(output.values, ["first", "partial", "new", "rotated"])

        let rewrite = try FileHandle(forWritingTo: file)
        try rewrite.truncate(atOffset: 0)
        try rewrite.write(contentsOf: Data("a longer replacement\n".utf8))
        try rewrite.close()
        try follower.poll()
        XCTAssertEqual(output.values, ["first", "partial", "new", "rotated", "a longer replacement"])
    }

    func testFileFollowerDoesNotReplayExistingFileAndReportsInvalidFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("home-assistant.log")
        try Data("old\n".utf8).write(to: file)
        let output = LogCollector()
        let follower = FileLogFollower(url: file, emit: output.append, reportError: { _ in })
        try follower.poll()
        XCTAssertEqual(output.values, [])
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("fresh\n".utf8))
        try handle.close()
        try follower.poll()
        XCTAssertEqual(output.values, ["fresh"])

        let invalid = FileLogFollower(url: directory, emit: { _ in }, reportError: { _ in })
        XCTAssertThrowsError(try invalid.poll())
    }

    func testFileFollowerAutomaticallyForwardsNewEntries() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("home-assistant.log")
        let received = expectation(description: "A new file entry is forwarded")
        let follower = FileLogFollower(url: file, emit: { message in
            if message == "new entry" { received.fulfill() }
        }, reportError: { _ in })
        follower.start()
        try Data("new entry\n".utf8).write(to: file)
        wait(for: [received], timeout: 5)
        withExtendedLifetime(follower) {}
    }

    func testFileFollowerReportsMonitoringErrors() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let errors = LogCollector()
        let follower = FileLogFollower(url: directory, emit: { _ in },
                                       reportError: { errors.append($0.localizedDescription) })
        follower.start()
        XCTAssertEqual(errors.values.count, 1)
        withExtendedLifetime(follower) {}
    }

    func testRotationRetainsOnlyRecentDataAcrossWrites() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LogStore(directory: directory, maxBytes: 5, generations: 3)
        XCTAssertEqual(try store.read(), "")
        try store.write(Data("0123456789".utf8))
        try store.write(Data("abcdefghij".utf8))
        XCTAssertEqual(try store.read(), "56789abcdefghij")
    }

    func testReadsOnlyRecentHomeAssistantFileLog() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let coreLog = directory.appendingPathComponent("home-assistant.log")
        try Data("abcdefgh".utf8).write(to: coreLog)
        let store = try LogStore(directory: directory.appendingPathComponent("logs"), coreLog: coreLog,
                                 maxBytes: 5, generations: 2)
        try store.write(Data("s6".utf8))
        XCTAssertEqual(try store.read(), "s6\n--- Home Assistant ---\ndefgh")
    }
}
