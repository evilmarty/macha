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
    func testAppLogsUseMainDirectoryAndRotateWithoutColliding() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        let logs = try SupervisorAppLogs(directory: directory)
        let git = try await logs.store(for: "core_git_pull")
        try git.write(Data(repeating: 65, count: 1_048_576))
        try git.write(Data("new\n".utf8))
        XCTAssertEqual(
            try Data(contentsOf: directory.appendingPathComponent("core_git_pull.log")),
            Data("new\n".utf8))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("core_git_pull.log.1")).count, 1_048_576)
        let other = try await logs.store(for: "core_git_pull.1")
        try other.write(Data("other\n".utf8))
        XCTAssertEqual(
            try Data(contentsOf: directory.appendingPathComponent("core_git_pull.1.log")),
            Data("other\n".utf8))
        let attributes = try FileManager.default.attributesOfItem(
            atPath: directory.appendingPathComponent("core_git_pull.log").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        for slug in ["core", "core.1", "supervisor", "supervisor.2"] {
            do {
                _ = try await logs.store(for: slug)
                XCTFail("Reserved log name was accepted")
            } catch SupervisorAppLogsError.reservedName {}
        }
    }

    func testAppLogsRejectWritableSharedDirectory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try SupervisorAppLogs(directory: directory)) {
            guard case SupervisorAppRegistryError.invalidDirectory = $0 else {
                return XCTFail("Expected unsafe directory rejection")
            }
        }
    }

    func testOutputForwardingPreservesLinesAcrossWritesAndFlushes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = LogCollector()
        let store = try LogStore(
            directory: directory, output: output.append, fileOutput: { _ in },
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
        let follower = FileLogFollower(
            url: file,
            emit: { message in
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
        let follower = FileLogFollower(
            url: directory, emit: { _ in },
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

    func testSupervisorLogIsPrivateSeparateAndPersistsAcrossRotation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = try LogStore(directory: directory)
        try core.write(Data("Core output\n".utf8))
        let supervisor = try SupervisorLog(directory: directory, maxBytes: 64, generations: 2)
        try supervisor.record(String(repeating: "a", count: 100))
        try supervisor.record("latest event")

        let reopened = try SupervisorLog(directory: directory, maxBytes: 64, generations: 2)
        let content = try reopened.read()
        XCTAssertLessThanOrEqual(content.utf8.count, 128)
        XCTAssertTrue(content.hasSuffix("latest event\n"))
        XCTAssertFalse(content.contains("Core output"))
        XCTAssertEqual(try core.read(), "Core output\n")
        let attributes = try FileManager.default.attributesOfItem(
            atPath: directory.appendingPathComponent("supervisor.log").path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue & 0o777, 0o600)
    }

    func testSupervisorFollowIncludesSnapshotAndSubsequentWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = try SupervisorLog(directory: directory)
        try log.record("before")
        let stream = try log.follow()
        try log.record("after")
        var iterator = stream.makeAsyncIterator()
        let first = try await iterator.next()
        let second = try await iterator.next()
        XCTAssertTrue(String(decoding: try XCTUnwrap(first), as: UTF8.self).contains("before"))
        XCTAssertTrue(String(decoding: try XCTUnwrap(second), as: UTF8.self).contains("after"))
    }

    func testSlowSupervisorLogFollowerFailsInsteadOfLosingEntries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = try SupervisorLog(directory: directory)
        let stream = try log.follow()
        for index in 0..<129 { try log.record("entry \(index)") }
        var iterator = stream.makeAsyncIterator()
        do {
            while try await iterator.next() != nil {}
            XCTFail("An overflowing follower must fail")
        } catch SupervisorLogError.slowConsumer {
        }
    }

    func testSupervisorLogCursorPagesAndExpiresAfterRotation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = try SupervisorLog(directory: directory, maxBytes: 120, generations: 2)
        for index in 0..<4 { try log.record("entry \(index)") }
        let latest = try log.query(range: nil, lines: 2, follow: false)
        let cursor = try XCTUnwrap(latest.cursor)
        XCTAssertTrue(String(decoding: latest.data, as: UTF8.self).contains("entry 2"))
        let previous = try log.query(range: "entries=\(cursor):-2:2", lines: nil, follow: false)
        let text = String(decoding: previous.data, as: UTF8.self)
        XCTAssertTrue(text.contains("entry 0"))
        XCTAssertFalse(text.contains("entry 2"))
        let resume = try log.query(range: "entries=\(cursor):1:2", lines: nil, follow: false)
        XCTAssertTrue(String(decoding: resume.data, as: UTF8.self).contains("entry 3"))
        for index in 4..<20 { try log.record("entry \(index)") }
        XCTAssertThrowsError(try log.query(range: "entries=\(cursor):0:2", lines: nil, follow: false)) {
            guard case SupervisorLogError.staleCursor = $0 else { return XCTFail("Expected stale cursor") }
        }
    }

    func testReadsOnlyRecentHomeAssistantFileLog() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let coreLog = directory.appendingPathComponent("home-assistant.log")
        try Data("abcdefgh".utf8).write(to: coreLog)
        let store = try LogStore(
            directory: directory.appendingPathComponent("logs"), coreLog: coreLog,
            maxBytes: 5, generations: 2)
        try store.write(Data("s6".utf8))
        XCTAssertEqual(try store.read(), "s6\n--- Home Assistant ---\ndefgh")
    }
}
