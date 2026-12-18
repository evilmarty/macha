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
        XCTAssertEqual(initial.logMaxBytes, 1_048_576)
        XCTAssertEqual(initial.logGenerations, 3)
        XCTAssertEqual(initial.appRepositories, [])
        XCTAssertNotNil(defaults.object(forKey: "CoreImage"))
        defaults.set(false, forKey: "StartCoreAutomatically")
        defaults.set(4096, forKey: "LogMaxBytes")
        defaults.set(5, forKey: "LogGenerations")
        defaults.set(["https://example.com/apps"], forKey: "AppRepositories")
        defaults.set("example/image", forKey: "CoreImage")
        let configured = try MachaPreferences(defaults: defaults)
        XCTAssertFalse(configured.startCoreAutomatically)
        XCTAssertEqual(configured.logMaxBytes, 4096)
        XCTAssertEqual(configured.logGenerations, 5)
        XCTAssertEqual(configured.appRepositories, ["https://example.com/apps"])
        XCTAssertEqual(configured.coreImage, "example/image")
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
        defaults.set(["duplicate", "duplicate"], forKey: "AppRepositories")
        XCTAssertThrowsError(try MachaPreferences(defaults: defaults))
        defaults.removeObject(forKey: "AppRepositories")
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

    func testCoreImageMustHaveSupportedDigest() throws {
        XCTAssertNoThrow(try MachaRuntime.validateSupervisedImageDigest(ArchiveHelper.supportedImageDigest))
        XCTAssertThrowsError(try MachaRuntime.validateSupervisedImageDigest("sha256:unsupported"))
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
}
