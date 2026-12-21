import Darwin
import Foundation
import XCTest

@testable import MachaCore

final class HostSystemLogTests: XCTestCase {
    private static let testBootID = "0123456789abcdef0123456789abcdef"

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func bodyString(_ response: SupervisorHTTPResponse) throws -> String {
        guard case .data(let data) = response.body else {
            XCTFail("Expected static data body")
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func makeHostEndpoint(url: URL, maxBytes: Int = HostSystemLog.defaultMaxBytes) -> SupervisorHostEndpoint {
        let systemLog = HostSystemLog(url: url, maxBytes: maxBytes, pollInterval: .milliseconds(25))
        return SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: systemLog, bootID: { Self.testBootID }),
            bootID: { Self.testBootID },
            hostname: { "mac-mini" }
        )
    }

    private func collectUntil(
        iterator: inout AsyncThrowingStream<Data, Error>.AsyncIterator,
        contains expected: String
    ) async throws -> String {
        var collected = ""
        while !collected.contains(expected) {
            guard let chunk = try await iterator.next() else { break }
            collected += String(decoding: chunk, as: UTF8.self)
        }
        return collected
    }

    func testHostLogsSnapshotLinesAcceptAndNoColors() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("system.log")
        let content = """
            Dec 20 00:01:00 host syslogd[1]: line 1
            Dec 20 00:02:00 host syslogd[1]: \u{1B}[32mline 2\u{1B}[0m
            Dec 20 00:03:00 host syslogd[1]: line 3
            Dec 20 00:04:00 host syslogd[1]: line 4

            """
        try Data(content.utf8).write(to: fileURL)

        let endpoint = makeHostEndpoint(url: fileURL)

        // Default /host/logs returns text/plain with x-first-cursor and x-accel-buffering
        let res = await endpoint.response(to: .init(method: "GET", target: "/host/logs", range: nil, body: Data()))
        XCTAssertEqual(res.status, 200)
        XCTAssertEqual(res.contentType, "text/plain")
        XCTAssertEqual(res.headers["x-accel-buffering"], "no")
        XCTAssertNotNil(res.headers["x-first-cursor"])
        XCTAssertEqual(try bodyString(res), content)

        // /host/logs/latest?lines=2&no_colors=1 with Accept: text/x-log
        let latest = await endpoint.response(
            to: .init(
                method: "GET",
                target: "/host/logs/latest?lines=2&no_colors=1",
                range: nil,
                body: Data(),
                accept: "text/x-log"
            ))
        XCTAssertEqual(latest.status, 200)
        XCTAssertEqual(latest.contentType, "text/x-log")
        XCTAssertEqual(
            try bodyString(latest),
            "Dec 20 00:03:00 host syslogd[1]: line 3\nDec 20 00:04:00 host syslogd[1]: line 4\n"
        )

        // Unacceptable Accept header -> 406
        let unacceptable = await endpoint.response(
            to: .init(
                method: "GET",
                target: "/host/logs",
                range: nil,
                body: Data(),
                accept: "application/json"
            ))
        XCTAssertEqual(unacceptable.status, 406)
    }

    func testRangeEntriesPaginationAndStaleCursorDetection() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("system.log")
        let initial = (1...6).map { "line \($0)\n" }.joined()
        try Data(initial.utf8).write(to: fileURL)

        let endpoint = makeHostEndpoint(url: fileURL)

        // Last 2 lines via Range: entries=:-2:2
        let tailRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: "entries=:-2:2", body: Data()
            ))
        XCTAssertEqual(tailRes.status, 200)
        XCTAssertEqual(try bodyString(tailRes), "line 5\nline 6\n")
        let cursor5 = try XCTUnwrap(tailRes.headers["x-first-cursor"])

        // Walk backward from cursor5 by 2 lines
        let prevRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: "entries=\(cursor5):-2:2", body: Data()
            ))
        XCTAssertEqual(prevRes.status, 200)
        XCTAssertEqual(try bodyString(prevRes), "line 3\nline 4\n")

        // Appending new lines preserves cursor validity
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("line 7\n".utf8))
        try handle.close()

        let afterAppend = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: "entries=\(cursor5):2:5", body: Data()
            ))
        XCTAssertEqual(afterAppend.status, 200)
        XCTAssertEqual(try bodyString(afterAppend), "line 7\n")

        // Invalid range -> 400
        let invalidRange = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: "bytes=0-10", body: Data()
            ))
        XCTAssertEqual(invalidRange.status, 400)

        // Truncate and overwrite in place -> stale cursor (410)
        try Data(
            "replaced line 1\nreplaced line 2\nreplaced line 3\nreplaced line 4\nreplaced line 5\nreplaced line 6\n"
                .utf8
        )
        .write(to: fileURL)
        let staleAfterOverwrite = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: "entries=\(cursor5):0:2", body: Data()
            ))
        XCTAssertEqual(staleAfterOverwrite.status, 410)

        // Rotation (new inode) -> stale cursor (410)
        let freshRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: "entries=:0:2", body: Data()
            ))
        let freshCursor = try XCTUnwrap(freshRes.headers["x-first-cursor"])
        let rotatedURL = dir.appendingPathComponent("system.log.0")
        try FileManager.default.moveItem(at: fileURL, to: rotatedURL)
        try Data("new file line 1\n".utf8).write(to: fileURL)

        let staleAfterRotation = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: "entries=\(freshCursor):0:2", body: Data()
            ))
        XCTAssertEqual(staleAfterRotation.status, 410)
    }

    func testLargeFileBoundedWindowAndLineAlignment() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("system.log")
        // Write 200 lines of 20 bytes each = 4,000 bytes, with maxBytes = 256
        let lines = (1...200).map { String(format: "entry-%04d-payload!\n", $0) }
        try Data(lines.joined().utf8).write(to: fileURL)

        let endpoint = makeHostEndpoint(url: fileURL, maxBytes: 256)
        let res = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs?lines=1000", range: nil, body: Data()
            ))
        XCTAssertEqual(res.status, 200)
        let body = try bodyString(res)
        XCTAssertLessThanOrEqual(body.utf8.count, 256)
        XCTAssertTrue(
            body.hasPrefix("entry-"),
            "Expected bounded window to start on a clean line boundary, got: \(body.prefix(30))")
        XCTAssertTrue(body.hasSuffix("entry-0200-payload!\n"))
    }

    func testMissingAndUnreadableFileHandling() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let missingURL = dir.appendingPathComponent("does-not-exist.log")
        let endpoint = makeHostEndpoint(url: missingURL)

        // Missing file returns 200 empty body
        let missingRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: nil, body: Data()
            ))
        XCTAssertEqual(missingRes.status, 200)
        XCTAssertEqual(try bodyString(missingRes), "")
        XCTAssertNil(missingRes.headers["x-first-cursor"])

        // Missing file with cursor returns 410
        let staleRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: "entries=1.2.0.abc:0:10", body: Data()
            ))
        XCTAssertEqual(staleRes.status, 410)

        // Directory (non-regular file) returns 500
        let dirEndpoint = makeHostEndpoint(url: dir)
        let dirRes = await dirEndpoint.response(
            to: .init(
                method: "GET", target: "/host/logs", range: nil, body: Data()
            ))
        XCTAssertEqual(dirRes.status, 500)

        // Unreadable file (0o000) returns 500 when not running as root
        if geteuid() != 0 {
            let unreadableURL = dir.appendingPathComponent("unreadable.log")
            try Data("secret\n".utf8).write(to: unreadableURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableURL.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableURL.path)
            }

            let unreadableEndpoint = makeHostEndpoint(url: unreadableURL)
            let unreadableRes = await unreadableEndpoint.response(
                to: .init(
                    method: "GET", target: "/host/logs", range: nil, body: Data()
                ))
            XCTAssertEqual(unreadableRes.status, 500)
        }
    }

    func testFollowStreamsAppendsRotationAndTruncation() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("system.log")
        try Data("initial line\n".utf8).write(to: fileURL)

        let endpoint = makeHostEndpoint(url: fileURL)
        let res = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs/follow", range: nil, body: Data(), accept: "text/x-log"
            ))
        XCTAssertEqual(res.status, 200)
        XCTAssertEqual(res.contentType, "text/x-log")
        guard case .stream(let stream) = res.body else {
            return XCTFail("Expected streaming response")
        }

        var iterator = stream.makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(String(decoding: first ?? Data(), as: UTF8.self), "initial line\n")

        // 1. Append to existing file
        let appendHandle = try FileHandle(forWritingTo: fileURL)
        try appendHandle.seekToEnd()
        try appendHandle.write(contentsOf: Data("appended line\n".utf8))
        try appendHandle.close()

        let appended = try await collectUntil(iterator: &iterator, contains: "appended line\n")
        XCTAssertEqual(appended, "appended line\n")

        // 2. Log rotation: rename old file, write trailing line to old inode, create new file
        let rotatedURL = dir.appendingPathComponent("system.log.0")
        try FileManager.default.moveItem(at: fileURL, to: rotatedURL)
        let oldHandle = try FileHandle(forWritingTo: rotatedURL)
        try oldHandle.seekToEnd()
        try oldHandle.write(contentsOf: Data("last old line\n".utf8))
        try oldHandle.close()
        try Data("first rotated line\n".utf8).write(to: fileURL)

        let rotated = try await collectUntil(iterator: &iterator, contains: "first rotated line\n")
        XCTAssertTrue(rotated.contains("last old line\n"))
        XCTAssertTrue(rotated.contains("first rotated line\n"))

        // 3. In-place truncation to smaller size
        let truncHandle = try FileHandle(forWritingTo: fileURL)
        try truncHandle.truncate(atOffset: 0)
        try truncHandle.write(contentsOf: Data("trunc\n".utf8))
        try truncHandle.close()

        let truncated = try await collectUntil(iterator: &iterator, contains: "trunc\n")
        XCTAssertEqual(truncated, "trunc\n")

        // 4. In-place overwrite with larger content (same inode, different boundary)
        let overwriteHandle = try FileHandle(forWritingTo: fileURL)
        try overwriteHandle.truncate(atOffset: 0)
        try overwriteHandle.write(contentsOf: Data("overwritten-larger-line\n".utf8))
        try overwriteHandle.close()

        let overwritten = try await collectUntil(iterator: &iterator, contains: "overwritten-larger-line\n")
        XCTAssertEqual(overwritten, "overwritten-larger-line\n")
    }

    func testFollowWaitsForMissingFileCreation() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("system.log")
        let endpoint = makeHostEndpoint(url: fileURL)

        let res = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs/follow", range: nil, body: Data()
            ))
        XCTAssertEqual(res.status, 200)
        guard case .stream(let stream) = res.body else {
            return XCTFail("Expected streaming response")
        }

        var iterator = stream.makeAsyncIterator()
        try await Task.sleep(for: .milliseconds(50))
        try Data("appeared later\n".utf8).write(to: fileURL)

        let received = try await collectUntil(iterator: &iterator, contains: "appeared later\n")
        XCTAssertEqual(received, "appeared later\n")
    }

    func testRouterDispatchesV1AndV2HostLogsToSystemLog() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [logsDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let systemLogURL = dir.appendingPathComponent("system.log")
        try Data("macos host syslog entry\n".utf8).write(to: systemLogURL)

        let supervisorLog = try SupervisorLog(directory: logsDir)
        try supervisorLog.record("supervisor-only entry")

        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: supervisorLog, bootID: { Self.testBootID }),
            jobs: SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: jobsDir)),
            downloads: SupervisorBackupDownloadEndpoint(storage: try SupervisorBackupStorage(directory: backupsDir)),
            host: makeHostEndpoint(url: systemLogURL)
        )

        let v1Host = await router.response(
            to: .init(method: "GET", target: "/host/logs/latest", range: nil, body: Data()))
        XCTAssertEqual(v1Host.status, 200)
        XCTAssertEqual(try bodyString(v1Host), "macos host syslog entry\n")

        let v2Host = await router.response(to: .init(method: "GET", target: "/v2/host/logs", range: nil, body: Data()))
        XCTAssertEqual(v2Host.status, 200)
        XCTAssertEqual(try bodyString(v2Host), "macos host syslog entry\n")

        // Supervisor logs remain separate
        let supRes = await router.response(
            to: .init(method: "GET", target: "/supervisor/logs", range: nil, body: Data()))
        XCTAssertEqual(supRes.status, 200)
        XCTAssertTrue(try bodyString(supRes).contains("supervisor-only entry"))
        XCTAssertFalse(try bodyString(supRes).contains("macos host syslog entry"))
    }
}
