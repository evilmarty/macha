import Foundation
import XCTest

@testable import MachaCore

final class SupervisorGuestFenceTests: XCTestCase {
    func testInterruptedSessionFromLiveProcessRequiresRebootAndDifferentBootRecovers() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let boot = UUID()
        let fence = SupervisorGuestFence(directory: directory, boot: boot)
        XCTAssertEqual(try fence.inspect(), .clear)
        try fence.begin()
        XCTAssertEqual(try fence.inspect(), .active)
        XCTAssertThrowsError(try fence.begin()) { XCTAssertTrue($0 is SupervisorGuestFenceError) }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("supervisor-guests.plist").path
            ))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("supervisor.plist").path
            ))

        let next = SupervisorGuestFence(directory: directory, boot: UUID())
        XCTAssertEqual(try next.inspect(), .recoverable(boot))
        XCTAssertThrowsError(try next.begin())
        XCTAssertThrowsError(try next.clear(expectedBoot: UUID()))
        XCTAssertEqual(try next.inspect(), .recoverable(boot))
        try next.clear(expectedBoot: boot)
        try next.begin()
        XCTAssertEqual(try next.inspect(), .active)
    }

    func testExitedProcessOnSameBootIsRecoverableWithoutReboot() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let boot = UUID()
        let exitedOwner = SupervisorGuestFence.ProcessIdentity(pid: 999_999, startSec: 1_700_000_000, startUsec: 123)
        let crashed = SupervisorGuestFence(
            directory: directory, boot: boot, process: exitedOwner, isProcessAlive: { _ in false }
        )
        try crashed.begin()

        let relaunched = SupervisorGuestFence(
            directory: directory, boot: boot,
            isProcessAlive: { $0 != exitedOwner }
        )
        XCTAssertEqual(try relaunched.inspect(), .recoverable(boot))
        XCTAssertThrowsError(try relaunched.begin())
        try relaunched.clear(expectedBoot: boot)
        try relaunched.begin()
        XCTAssertEqual(try relaunched.inspect(), .active)
    }

    func testReusedPIDWithDifferentStartTimeIsRecoverable() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let boot = UUID()
        let current = try SupervisorGuestFence.currentProcess()
        let reused = SupervisorGuestFence.ProcessIdentity(
            pid: current.pid, startSec: current.startSec - 10, startUsec: current.startUsec
        )
        let previous = SupervisorGuestFence(directory: directory, boot: boot, process: reused)
        try previous.begin()

        let relaunched = SupervisorGuestFence(directory: directory, boot: boot)
        XCTAssertEqual(try relaunched.inspect(), .recoverable(boot))
        try relaunched.clear(expectedBoot: boot)
        try relaunched.begin()
        XCTAssertEqual(try relaunched.inspect(), .active)
    }

    func testCleanShutdownAllowsAnotherLaunchOnSameBoot() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let boot = UUID()
        let fence = SupervisorGuestFence(directory: directory, boot: boot)
        try fence.begin()
        try fence.clear(expectedBoot: boot)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("supervisor.plist").path
            ))
        try fence.begin()
        XCTAssertEqual(try fence.inspect(), .active)
    }

    func testInvalidOrLinkedRecordsFailClosed() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("supervisor.plist")
        try Data("invalid".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let fence = SupervisorGuestFence(directory: directory, boot: UUID())
        XCTAssertThrowsError(try fence.inspect())
        XCTAssertThrowsError(try fence.begin())
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "/dev/null")
        XCTAssertThrowsError(try fence.inspect())
        XCTAssertThrowsError(try fence.begin())
    }

    func testCurrentBootAndProcessHaveStableIdentity() throws {
        XCTAssertEqual(try SupervisorGuestFence.currentBoot(), try SupervisorGuestFence.currentBoot())
        let process = try SupervisorGuestFence.currentProcess()
        XCTAssertEqual(process, try SupervisorGuestFence.currentProcess())
        XCTAssertTrue(SupervisorGuestFence.isProcessAlive(process))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
    }
}
