import Foundation
import XCTest
@testable import MachaCore

final class MachaPreferencesTests: XCTestCase {
    func testDefaultsAndConfiguredValues() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = try MachaPreferences(defaults: defaults)
        XCTAssertTrue(initial.startCoreAutomatically)
        XCTAssertFalse(initial.allowHostPowerControl)
        XCTAssertFalse(initial.bluetoothProxyEnabled)
        XCTAssertEqual(initial.logMaxBytes, 1_048_576)
        XCTAssertEqual(initial.logGenerations, 3)
        XCTAssertNil(defaults.object(forKey: "AppRepositories"))
        XCTAssertNil(defaults.object(forKey: "CoreImage"))
        defaults.set(false, forKey: "StartCoreAutomatically")
        MachaPreferences.saveAllowHostPowerControl(true, to: defaults)
        MachaPreferences.saveBluetoothProxyEnabled(true, to: defaults)
        defaults.set(4096, forKey: "LogMaxBytes")
        defaults.set(5, forKey: "LogGenerations")
        let configured = try MachaPreferences(defaults: defaults)
        XCTAssertFalse(configured.startCoreAutomatically)
        XCTAssertTrue(configured.allowHostPowerControl)
        XCTAssertTrue(configured.bluetoothProxyEnabled)
        XCTAssertEqual(configured.logMaxBytes, 4096)
        XCTAssertEqual(configured.logGenerations, 5)
    }

    func testInvalidPreferencesFailExplicitly() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for (key, value) in [("LogMaxBytes", 0), ("LogGenerations", 101)] {
            defaults.set(value, forKey: key)
            XCTAssertThrowsError(try MachaPreferences(defaults: defaults))
            defaults.removeObject(forKey: key)
        }
        defaults.set("yes", forKey: MachaPreferences.allowHostPowerControlKey)
        XCTAssertThrowsError(try MachaPreferences(defaults: defaults))
        defaults.removeObject(forKey: MachaPreferences.allowHostPowerControlKey)
        defaults.set("yes", forKey: MachaPreferences.bluetoothProxyEnabledKey)
        XCTAssertThrowsError(try MachaPreferences(defaults: defaults))
        defaults.removeObject(forKey: MachaPreferences.bluetoothProxyEnabledKey)
        defaults.set(67_108_864, forKey: "LogMaxBytes")
        XCTAssertThrowsError(try MachaPreferences(defaults: defaults))
    }

    func testRuntimeUsesConfiguredLogLimits() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(8, forKey: "LogMaxBytes")
        defaults.set(2, forKey: "LogGenerations")
        let preferences = try MachaPreferences(defaults: defaults)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try MachaRuntime(directory: directory, supervisedActivation: false, hostPortOverride: nil,
                                       preferences: preferences)
        try runtime.logs.write(Data("123456789".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("logs/core.1.log").path))
    }

    func testReadsValuesWrittenByDefaultsCommand() throws {
        let suite = "app.macha.test.\(UUID().uuidString)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["write", suite, "LogGenerations", "-int", "5"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(try MachaPreferences(defaults: defaults).logGenerations, 5)
    }

    func testSharedFolderOriginsPersistenceAndReset() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = try MachaPreferences(defaults: defaults)
        XCTAssertEqual(initial.sharedFolderOrigins, .default)
        XCTAssertNil(defaults.object(forKey: MachaPreferences.sharedFolderOriginsKey))

        var origins = SharedFolderOrigins()
        origins.setCustomURL(URL(fileURLWithPath: "/tmp/custom-media", isDirectory: true), for: .media)
        origins.setCustomURL(URL(fileURLWithPath: "/tmp/custom-ssl", isDirectory: true), for: .ssl)
        MachaPreferences.saveSharedFolderOrigins(origins, to: defaults)

        let reloaded = try MachaPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.sharedFolderOrigins.customURL(for: .media)?.path, "/tmp/custom-media")
        XCTAssertEqual(reloaded.sharedFolderOrigins.customURL(for: .ssl)?.path, "/tmp/custom-ssl")
        XCTAssertNil(reloaded.sharedFolderOrigins.customURL(for: .share))

        origins.setCustomURL(nil, for: .media)
        MachaPreferences.saveSharedFolderOrigins(origins, to: defaults)
        let afterSingleReset = try MachaPreferences(defaults: defaults)
        XCTAssertNil(afterSingleReset.sharedFolderOrigins.customURL(for: .media))
        XCTAssertEqual(afterSingleReset.sharedFolderOrigins.customURL(for: .ssl)?.path, "/tmp/custom-ssl")

        origins.resetAll()
        MachaPreferences.saveSharedFolderOrigins(origins, to: defaults)
        XCTAssertNil(defaults.object(forKey: MachaPreferences.sharedFolderOriginsKey))
        XCTAssertEqual(try MachaPreferences(defaults: defaults).sharedFolderOrigins, .default)
    }

    func testInvalidSharedFolderOriginsFailExplicitly() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let invalidValues: [Any] = [
            "not-a-dictionary",
            ["unknown_folder": "/tmp/foo"],
            ["media": "relative/path"],
            ["media": 123]
        ]
        for value in invalidValues {
            defaults.set(value, forKey: MachaPreferences.sharedFolderOriginsKey)
            XCTAssertThrowsError(try MachaPreferences(defaults: defaults))
            defaults.removeObject(forKey: MachaPreferences.sharedFolderOriginsKey)
        }
    }

    func testSharedFolderOriginValidation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let standardDir = root.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: standardDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(
            try MachaPreferences.validateSharedFolderOrigin(standardDir, for: .media).path,
            standardDir.standardizedFileURL.path
        )
        XCTAssertThrowsError(try MachaPreferences.validateSharedFolderOrigin(standardDir, for: .ssl)) { error in
            XCTAssertEqual(
                error as? SharedFolderValidationError,
                .insecurePermissions(standardDir.standardizedFileURL.path, requiresPrivate: true)
            )
        }

        let privateSSL = root.appendingPathComponent("ssl", isDirectory: true)
        try FileManager.default.createDirectory(at: privateSSL, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(
            try MachaPreferences.validateSharedFolderOrigin(privateSSL, for: .ssl).path,
            privateSSL.standardizedFileURL.path
        )

        let writableDir = root.appendingPathComponent("writable", isDirectory: true)
        try FileManager.default.createDirectory(at: writableDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o775])
        XCTAssertEqual(chmod(writableDir.path, 0o775), 0)
        XCTAssertThrowsError(try MachaPreferences.validateSharedFolderOrigin(writableDir, for: .share)) { error in
            XCTAssertEqual(
                error as? SharedFolderValidationError,
                .insecurePermissions(writableDir.standardizedFileURL.path, requiresPrivate: false)
            )
        }

        let symlinkDir = root.appendingPathComponent("symlink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: standardDir)
        XCTAssertThrowsError(try MachaPreferences.validateSharedFolderOrigin(symlinkDir, for: .media)) { error in
            XCTAssertEqual(
                error as? SharedFolderValidationError,
                .symlinkNotAllowed(symlinkDir.standardizedFileURL.path)
            )
        }

        let fileURL = root.appendingPathComponent("regular-file")
        try Data("x".utf8).write(to: fileURL)
        XCTAssertThrowsError(try MachaPreferences.validateSharedFolderOrigin(fileURL, for: .share)) { error in
            XCTAssertEqual(
                error as? SharedFolderValidationError,
                .notADirectory(fileURL.standardizedFileURL.path)
            )
        }

        let missingURL = root.appendingPathComponent("does-not-exist", isDirectory: true)
        XCTAssertThrowsError(try MachaPreferences.validateSharedFolderOrigin(missingURL, for: .backup)) { error in
            XCTAssertEqual(
                error as? SharedFolderValidationError,
                .doesNotExist(missingURL.standardizedFileURL.path)
            )
        }
    }
}
