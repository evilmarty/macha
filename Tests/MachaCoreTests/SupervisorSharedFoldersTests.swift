import Foundation
import XCTest
@testable import MachaCore

final class SupervisorSharedFoldersTests: XCTestCase {
    func testCreatesSharedFolderAndRejectsSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let share = try SupervisorSharedFolders.prepare(.share, in: root)
        XCTAssertEqual(share.lastPathComponent, "share")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("media"),
                                                   withDestinationURL: share)
        XCTAssertThrowsError(try SupervisorSharedFolders.prepare(.media, in: root))
        let config = root.appendingPathComponent("config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: config.appendingPathComponent(".macha-ssl"),
                                                   withDestinationURL: share)
        XCTAssertThrowsError(try SupervisorSharedFolders.prepare(.ssl, in: root))
        let publicConfigs = try SupervisorSharedFolders.prepare(.allAppConfigs, in: root)
        XCTAssertEqual(publicConfigs.lastPathComponent, "app_configs")
        XCTAssertNotEqual(publicConfigs, root.appendingPathComponent("apps"))
        let appConfig = try SupervisorSharedFolders.prepare(.appConfig, in: root, slug: "core_example")
        XCTAssertEqual(appConfig, publicConfigs.appendingPathComponent("core_example", isDirectory: true))
        try FileManager.default.createSymbolicLink(at: publicConfigs.appendingPathComponent("core_bad"),
                                                   withDestinationURL: share)
        XCTAssertThrowsError(try SupervisorSharedFolders.prepare(.appConfig, in: root, slug: "core_bad"))
        XCTAssertThrowsError(try SupervisorSharedFolders.prepare(.appConfig, in: root, slug: "../bad"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("backups"),
                                                   withDestinationURL: share)
        XCTAssertThrowsError(try SupervisorSharedFolders.prepare(.backup, in: root))
    }
}
