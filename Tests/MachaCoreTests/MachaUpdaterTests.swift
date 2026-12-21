import CryptoKit
import Foundation
import XCTest

@testable import MachaCore

final class MachaUpdaterTests: XCTestCase {
    private func makeFakeAppBundle(
        at appURL: URL,
        bundleIdentifier: String = "app.macha.supervisor",
        version: String = "0.1.0",
        marker: String = "old"
    ) throws {
        let fm = FileManager.default
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSURL, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleShortVersionString": version,
            "CFBundleExecutable": "macha",
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))
        try Data(marker.utf8).write(to: macOSURL.appendingPathComponent("macha"))
    }

    private func zipAppBundle(_ appURL: URL, to zipURL: URL) async throws -> String {
        let result = try await SubprocessRunner.run(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", appURL.path, zipURL.path],
            standardOutput: .capture(),
            standardError: .capture(),
            timeout: .seconds(30)
        )
        XCTAssertEqual(result.exitCode, 0, result.stderrString)
        return try MachaUpdater.sha256Hex(of: zipURL)
    }

    func testSigningIdentityMatching() {
        let teamA = MachaSigningIdentity(
            teamIdentifier: "TEAM123", leafCertificateSHA256: "aaa", signingIdentifier: "app.macha.supervisor")
        let teamASame = MachaSigningIdentity(
            teamIdentifier: "TEAM123", leafCertificateSHA256: "bbb", signingIdentifier: "app.macha.supervisor")
        let teamB = MachaSigningIdentity(
            teamIdentifier: "TEAM999", leafCertificateSHA256: "aaa", signingIdentifier: "app.macha.supervisor")
        let certOnly1 = MachaSigningIdentity(
            teamIdentifier: nil, leafCertificateSHA256: "ccc", signingIdentifier: "app.macha.supervisor")
        let certOnly2 = MachaSigningIdentity(
            teamIdentifier: nil, leafCertificateSHA256: "ccc", signingIdentifier: "app.macha.supervisor")
        let unsigned = MachaSigningIdentity(teamIdentifier: nil, leafCertificateSHA256: nil)
        let adHoc = MachaSigningIdentity(
            teamIdentifier: nil, leafCertificateSHA256: nil, isAdHoc: true, signingIdentifier: "app.macha.supervisor")
        let adHocOtherID = MachaSigningIdentity(
            teamIdentifier: nil, leafCertificateSHA256: nil, isAdHoc: true, signingIdentifier: "com.other.app")

        XCTAssertTrue(teamA.matches(teamASame))
        XCTAssertFalse(teamA.matches(teamB))
        XCTAssertTrue(certOnly1.matches(certOnly2))
        XCTAssertFalse(unsigned.matches(unsigned))
        XCTAssertFalse(teamA.matches(unsigned))

        // Ad-hoc -> ad-hoc with matching signing identifier is allowed
        XCTAssertTrue(adHoc.matches(adHoc))
        XCTAssertFalse(adHocOtherID.matches(adHoc))
        // One-way ad-hoc -> certificate-signed upgrade is allowed
        XCTAssertTrue(teamA.matches(adHoc))
        // Certificate-signed -> ad-hoc downgrade is rejected
        XCTAssertFalse(adHoc.matches(teamA))
        XCTAssertFalse(unsigned.matches(adHoc))
    }

    func testValidateInstallLocationRejectsNonAppAndTranslocatedPaths() async throws {
        let nonAppUpdater = MachaUpdater(currentAppURL: { URL(fileURLWithPath: "/tmp/macha-binary") })
        do {
            _ = try await nonAppUpdater.validateInstallLocation()
            XCTFail("Expected notAppBundle error")
        } catch let error as MachaUpdateError {
            XCTAssertEqual(error, .notAppBundle)
        }

        let translocatedUpdater = MachaUpdater(currentAppURL: {
            URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/1234/d/macHA.app")
        })
        do {
            _ = try await translocatedUpdater.validateInstallLocation()
            XCTFail("Expected appTranslocated error")
        } catch let error as MachaUpdateError {
            XCTAssertEqual(error, .appTranslocated)
        }
    }

    func testStageUpdateValidatesDigestBundleAndSignature() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let installedApp = root.appendingPathComponent("macHA.app", isDirectory: true)
        try makeFakeAppBundle(at: installedApp, version: "0.1.0", marker: "v1")

        let sourceDir = root.appendingPathComponent("src", isDirectory: true)
        let newApp = sourceDir.appendingPathComponent("macHA.app", isDirectory: true)
        try makeFakeAppBundle(at: newApp, version: "0.2.0", marker: "v2")
        let zipURL = root.appendingPathComponent("macHA-0.2.0.zip")
        let digest = try await zipAppBundle(newApp, to: zipURL)

        let downloadFromLocal: MachaUpdater.Download = { _, destination, progress in
            progress(0.5)
            try FileManager.default.copyItem(at: zipURL, to: destination)
            progress(1.0)
        }

        // 1. Missing digest fails
        let noDigestRelease = MachaReleaseInfo(
            version: "0.2.0", tag: "v0.2.0", assetName: "macHA-0.2.0.zip",
            downloadURL: URL(string: "https://example.com/macHA-0.2.0.zip")!,
            sha256Digest: nil
        )
        let updater = MachaUpdater(
            currentAppURL: { installedApp },
            download: downloadFromLocal,
            verifySignature: { _, _ in }
        )
        do {
            _ = try await updater.stageUpdate(for: noDigestRelease)
            XCTFail("Expected missingDigest")
        } catch let error as MachaUpdateError {
            XCTAssertEqual(error, .missingDigest)
        }

        // 2. Wrong digest fails
        let badDigestRelease = MachaReleaseInfo(
            version: "0.2.0", tag: "v0.2.0", assetName: "macHA-0.2.0.zip",
            downloadURL: URL(string: "https://example.com/macHA-0.2.0.zip")!,
            sha256Digest: String(repeating: "0", count: 64)
        )
        do {
            _ = try await updater.stageUpdate(for: badDigestRelease)
            XCTFail("Expected digestMismatch")
        } catch let error as MachaUpdateError {
            if case .digestMismatch(let expected, let actual) = error {
                XCTAssertEqual(expected, String(repeating: "0", count: 64))
                XCTAssertEqual(actual, digest)
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // 3. Signature mismatch fails
        let badSigUpdater = MachaUpdater(
            currentAppURL: { installedApp },
            download: downloadFromLocal,
            verifySignature: { _, _ in
                throw MachaUpdateError.signingIdentityMismatch("team mismatch")
            }
        )
        let validRelease = MachaReleaseInfo(
            version: "0.2.0", tag: "v0.2.0", assetName: "macHA-0.2.0.zip",
            downloadURL: URL(string: "https://example.com/macHA-0.2.0.zip")!,
            sha256Digest: digest
        )
        do {
            _ = try await badSigUpdater.stageUpdate(for: validRelease)
            XCTFail("Expected signingIdentityMismatch")
        } catch let error as MachaUpdateError {
            XCTAssertEqual(error, .signingIdentityMismatch("team mismatch"))
        }

        // 4. Valid archive + signature succeeds and swaps cleanly with detached helper
        let staged = try await updater.stageUpdate(for: validRelease)
        let relaunchMarker = root.appendingPathComponent("relaunched.txt")

        // Spawn a short-lived dummy process so the installer waits for its PID to exit
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["0.2"]
        try sleeper.run()

        try MachaUpdater.scheduleInstallAndRelaunch(
            staged,
            currentPID: sleeper.processIdentifier,
            relaunchCommand: ["/usr/bin/touch", relaunchMarker.path]
        )

        // Wait up to 5s for the swap & relaunch marker
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: relaunchMarker.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: relaunchMarker.path))

        let swappedContent = try String(
            contentsOf: installedApp.appendingPathComponent("Contents/MacOS/macha"), encoding: .utf8)
        XCTAssertEqual(swappedContent, "v2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.stagingDirectory.path))
    }

    func testValidateExtractedBundleRejectsMismatchedIDOrVersion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let badIDApp = root.appendingPathComponent("macHA.app", isDirectory: true)
        try makeFakeAppBundle(at: badIDApp, bundleIdentifier: "com.example.other", version: "0.2.0")
        XCTAssertThrowsError(try MachaUpdater.validateExtractedBundle(at: badIDApp, expectedVersion: "0.2.0"))

        let badVerDir = root.appendingPathComponent("v", isDirectory: true)
        let badVerApp = badVerDir.appendingPathComponent("macHA.app", isDirectory: true)
        try makeFakeAppBundle(at: badVerApp, bundleIdentifier: "app.macha.supervisor", version: "0.1.9")
        XCTAssertThrowsError(try MachaUpdater.validateExtractedBundle(at: badVerApp, expectedVersion: "0.2.0"))
    }
}
