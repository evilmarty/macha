import Foundation
import XCTest

@testable import MachaCore

final class SubprocessRunnerTests: XCTestCase {
    func testLargeStdoutAndStderrDoNotDeadlock() async throws {
        // Write 256 KiB to both stdout and stderr (each 4x the macOS 64 KiB pipe buffer).
        let result = try await SubprocessRunner.run(
            executable: "/bin/sh",
            arguments: [
                "-c",
                "head -c 262144 /dev/zero | tr '\\0' 'A'; head -c 262144 /dev/zero | tr '\\0' 'B' >&2",
            ],
            standardOutput: .capture(),
            standardError: .capture(),
            timeout: .seconds(10)
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.count, 262_144)
        XCTAssertEqual(result.stderr.count, 262_144)
        XCTAssertTrue(result.stdout.allSatisfy { $0 == UInt8(ascii: "A") })
        XCTAssertTrue(result.stderr.allSatisfy { $0 == UInt8(ascii: "B") })
    }

    func testCaptureMaxBytesRetainsTail() async throws {
        let result = try await SubprocessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "printf '0123456789abcdef'"],
            standardOutput: .capture(maxBytes: 6),
            standardError: .discard,
            timeout: .seconds(5)
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdoutString, "abcdef")
    }

    func testTimeoutTerminatesChildAndThrowsTimedOut() async {
        do {
            _ = try await SubprocessRunner.run(
                executable: "/bin/sleep",
                arguments: ["30"],
                timeout: .milliseconds(150)
            )
            XCTFail("Expected SubprocessError.timedOut")
        } catch let error as SubprocessError {
            XCTAssertEqual(error, .timedOut("/bin/sleep"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testTaskCancellationTerminatesChildAndThrowsCancellationError() async {
        let task = Task {
            try await SubprocessRunner.run(
                executable: "/bin/sleep",
                arguments: ["30"],
                timeout: .seconds(30)
            )
        }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLaunchFailureWithTimeoutThrowsCleanly() async {
        do {
            _ = try await SubprocessRunner.run(
                executable: "/nonexistent/macha-missing-binary-\(UUID().uuidString)",
                arguments: [],
                standardOutput: .capture(),
                standardError: .capture(),
                timeout: .seconds(5)
            )
            XCTFail("Expected launch error")
        } catch is SubprocessError {
            XCTFail("Expected POSIX/Cocoa launch error, not timeout")
        } catch {
            // Expected launch failure without crashing on suspended DispatchSource
        }
    }
}
