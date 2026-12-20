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
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("ssl"),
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

    func testCustomOriginsResolveAndValidate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let customRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: customRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: customRoot)
        }

        let customMedia = customRoot.appendingPathComponent("media", isDirectory: true)
        let customShare = customRoot.appendingPathComponent("share", isDirectory: true)
        let customSSL = customRoot.appendingPathComponent("ssl", isDirectory: true)
        let customBackup = customRoot.appendingPathComponent("backup", isDirectory: true)
        let customAppConfigs = customRoot.appendingPathComponent("app_configs", isDirectory: true)
        for dir in [customMedia, customShare, customBackup, customAppConfigs] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o755])
        }
        try FileManager.default.createDirectory(at: customSSL, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        var origins = SharedFolderOrigins()
        origins.setCustomURL(customMedia, for: .media)
        origins.setCustomURL(customShare, for: .share)
        origins.setCustomURL(customSSL, for: .ssl)
        origins.setCustomURL(customBackup, for: .backup)
        origins.setCustomURL(customAppConfigs, for: .appConfigs)

        XCTAssertEqual(
            try SupervisorSharedFolders.prepare(.media, in: root, origins: origins).path,
            customMedia.standardizedFileURL.path
        )
        XCTAssertEqual(
            try SupervisorSharedFolders.prepare(.share, in: root, origins: origins).path,
            customShare.standardizedFileURL.path
        )
        XCTAssertEqual(
            try SupervisorSharedFolders.prepare(.ssl, in: root, origins: origins).path,
            customSSL.standardizedFileURL.path
        )
        XCTAssertEqual(
            try SupervisorSharedFolders.prepare(.backup, in: root, origins: origins).path,
            customBackup.standardizedFileURL.path
        )
        XCTAssertEqual(
            try SupervisorSharedFolders.prepare(.allAppConfigs, in: root, origins: origins).path,
            customAppConfigs.standardizedFileURL.path
        )
        let appConfig = try SupervisorSharedFolders.prepare(.appConfig, in: root, slug: "core_demo", origins: origins)
        XCTAssertEqual(appConfig.path, customAppConfigs.appendingPathComponent("core_demo").standardizedFileURL.path)

        try FileManager.default.createSymbolicLink(
            at: customAppConfigs.appendingPathComponent("core_symlink"),
            withDestinationURL: customShare
        )
        XCTAssertThrowsError(
            try SupervisorSharedFolders.prepare(.appConfig, in: root, slug: "core_symlink", origins: origins)
        )

        let symlinkMedia = customRoot.appendingPathComponent("media_link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkMedia, withDestinationURL: customMedia)
        origins.setCustomURL(symlinkMedia, for: .media)
        XCTAssertThrowsError(try SupervisorSharedFolders.prepare(.media, in: root, origins: origins))
    }

    func testLocalAppsAndAddonsResolveToAddonsLocalAndRejectSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let localApps = try SupervisorSharedFolders.prepare(.localApps, in: root)
        let addons = try SupervisorSharedFolders.prepare(.addons, in: root)
        let expected = root.appendingPathComponent("addons/local", isDirectory: true)
        XCTAssertEqual(localApps, expected)
        XCTAssertEqual(addons, expected)
        XCTAssertTrue(SupervisorSharedFolders.sharedFolders(for: [
            .init(folder: .localApps, readOnly: false),
            .init(folder: .addons, readOnly: true)
        ]).isEmpty)

        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.removeItem(at: expected)
        try FileManager.default.createSymbolicLink(at: expected, withDestinationURL: target)
        XCTAssertThrowsError(try SupervisorSharedFolders.prepare(.localApps, in: root))
        XCTAssertThrowsError(try SupervisorSharedFolders.prepare(.addons, in: root))

        let addonsDir = root.appendingPathComponent("addons", isDirectory: true)
        try FileManager.default.removeItem(at: addonsDir)
        try FileManager.default.createSymbolicLink(at: addonsDir, withDestinationURL: target)
        XCTAssertThrowsError(try SupervisorSharedFolders.prepare(.localApps, in: root))
    }
}
