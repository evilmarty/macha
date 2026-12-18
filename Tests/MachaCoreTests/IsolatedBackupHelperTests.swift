import Foundation
import XCTest
@testable import MachaCore

final class IsolatedBackupHelperTests: XCTestCase {
    func testMountsMustBePrivateDisjointDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let runs = root.appendingPathComponent("runs")
        let workspace = root.appendingPathComponent("work")
        let source = root.appendingPathComponent("source")
        for directory in [runs, workspace, source] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let candidate = workspace.appendingPathComponent("candidate")
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertNoThrow(try IsolatedBackupHelper.validateMounts(
            runs: runs, workspace: candidate, source: source
        ))
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            runs: runs, workspace: candidate, source: nil
        ))
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            runs: runs, workspace: candidate, source: workspace
        ))
        try Data().write(to: workspace.appendingPathComponent("unexpected"))
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            runs: runs, workspace: candidate, source: source
        ))
        try FileManager.default.removeItem(at: workspace.appendingPathComponent("unexpected"))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            runs: runs, workspace: candidate, source: link
        ))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            runs: runs, workspace: candidate, source: source
        ))
    }
}
