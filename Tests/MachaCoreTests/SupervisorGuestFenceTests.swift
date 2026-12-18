import Foundation
import XCTest
@testable import MachaCore

final class SupervisorGuestFenceTests: XCTestCase {
    func testInterruptedSessionRequiresRebootAndRecovery() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let boot = UUID()
        let fence = SupervisorGuestFence(directory: directory, boot: boot)
        XCTAssertEqual(try fence.inspect(), .clear)
        try fence.begin()
        XCTAssertEqual(try fence.inspect(), .sameBoot)
        XCTAssertThrowsError(try fence.begin()) { XCTAssertTrue($0 is SupervisorGuestFenceError) }

        let next = SupervisorGuestFence(directory: directory, boot: UUID())
        XCTAssertEqual(try next.inspect(), .previousBoot(boot))
        XCTAssertThrowsError(try next.begin())
        XCTAssertThrowsError(try next.clear(expectedBoot: UUID()))
        XCTAssertEqual(try next.inspect(), .previousBoot(boot))
        try next.clear(expectedBoot: boot)
        try next.begin()
        XCTAssertEqual(try next.inspect(), .sameBoot)
    }

    func testCleanShutdownAllowsAnotherLaunchOnSameBoot() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let boot = UUID()
        let fence = SupervisorGuestFence(directory: directory, boot: boot)
        try fence.begin()
        try fence.clear(expectedBoot: boot)
        try fence.begin()
        XCTAssertEqual(try fence.inspect(), .sameBoot)
    }

    func testInvalidOrLinkedRecordsFailClosed() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("supervisor-guests.plist")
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

    func testCurrentBootHasStableIdentity() throws {
        XCTAssertEqual(try SupervisorGuestFence.currentBoot(), try SupervisorGuestFence.currentBoot())
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }
}
