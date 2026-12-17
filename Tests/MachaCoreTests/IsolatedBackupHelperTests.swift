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
        XCTAssertNoThrow(try IsolatedBackupHelper.validateMounts(
            .archive, runs: runs, workspace: workspace, source: source
        ))
        XCTAssertNoThrow(try IsolatedBackupHelper.validateMounts(
            .validate, runs: runs, workspace: workspace, source: nil
        ))
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            .archive, runs: runs, workspace: workspace, source: nil
        ))
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            .validate, runs: runs, workspace: workspace, source: source
        ))
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            .archive, runs: runs, workspace: root, source: source
        ))
        let candidate = workspace.appendingPathComponent("candidate")
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertNoThrow(try IsolatedBackupHelper.validateMounts(
            .restore, runs: runs, workspace: candidate, source: source
        ))
        try Data().write(to: workspace.appendingPathComponent("unexpected"))
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            .restore, runs: runs, workspace: candidate, source: source
        ))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            .archive, runs: runs, workspace: workspace, source: link
        ))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
        XCTAssertThrowsError(try IsolatedBackupHelper.validateMounts(
            .archive, runs: runs, workspace: workspace, source: source
        ))
    }
}
