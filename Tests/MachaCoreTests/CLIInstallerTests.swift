import Foundation
import XCTest

@testable import MachaCore

final class CLIInstallerTests: XCTestCase {
    func testInstallUpdateAndUninstallInWritableDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-cli-installer-\(UUID().uuidString)", isDirectory: true)
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let appA = root.appendingPathComponent("macHA-A.app/Contents/MacOS", isDirectory: true)
        let appB = root.appendingPathComponent("macHA-B.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cliA = appA.appendingPathComponent("ha")
        let cliB = appB.appendingPathComponent("ha")
        FileManager.default.createFile(atPath: cliA.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        FileManager.default.createFile(atPath: cliB.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        let linkURL = binDir.appendingPathComponent("ha")

        XCTAssertEqual(CLIInstaller.status(linkURL: linkURL, bundledCLIURL: nil), .unavailable)
        XCTAssertEqual(
            CLIInstaller.status(linkURL: linkURL, bundledCLIURL: cliA),
            .notInstalled(linkURL: linkURL)
        )

        try CLIInstaller.install(linkURL: linkURL, bundledCLIURL: cliA)
        XCTAssertEqual(
            CLIInstaller.status(linkURL: linkURL, bundledCLIURL: cliA),
            .installed(linkURL: linkURL, targetURL: cliA.standardizedFileURL)
        )
        XCTAssertEqual(
            CLIInstaller.status(linkURL: linkURL, bundledCLIURL: cliB),
            .installedElsewhere(linkURL: linkURL, currentTarget: cliA.standardizedFileURL)
        )

        // Updating from another app copy replaces the symlink.
        try CLIInstaller.install(linkURL: linkURL, bundledCLIURL: cliB)
        XCTAssertEqual(
            CLIInstaller.status(linkURL: linkURL, bundledCLIURL: cliB),
            .installed(linkURL: linkURL, targetURL: cliB.standardizedFileURL)
        )

        try CLIInstaller.uninstall(linkURL: linkURL, bundledCLIURL: cliB)
        XCTAssertEqual(
            CLIInstaller.status(linkURL: linkURL, bundledCLIURL: cliB),
            .notInstalled(linkURL: linkURL)
        )
    }

    func testConflictIsNeverOverwrittenOrRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-cli-conflict-\(UUID().uuidString)", isDirectory: true)
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let appDir = root.appendingPathComponent("macHA.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cliURL = appDir.appendingPathComponent("ha")
        FileManager.default.createFile(atPath: cliURL.path, contents: Data(), attributes: [.posixPermissions: 0o755])

        let linkURL = binDir.appendingPathComponent("ha")
        FileManager.default.createFile(atPath: linkURL.path, contents: Data("other".utf8))

        XCTAssertEqual(
            CLIInstaller.status(linkURL: linkURL, bundledCLIURL: cliURL),
            .conflict(linkURL: linkURL)
        )
        XCTAssertThrowsError(try CLIInstaller.install(linkURL: linkURL, bundledCLIURL: cliURL)) { error in
            XCTAssertEqual(error as? CLIInstallerError, .conflict(linkURL))
        }
        XCTAssertThrowsError(try CLIInstaller.uninstall(linkURL: linkURL, bundledCLIURL: cliURL)) { error in
            XCTAssertEqual(error as? CLIInstallerError, .conflict(linkURL))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: linkURL.path))
    }
}
