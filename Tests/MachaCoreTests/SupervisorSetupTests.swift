import Foundation
import XCTest
@testable import MachaCore

final class SupervisorSetupTests: XCTestCase {
    func testExistingInstallationIsNotActivatedOrModified() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
        try Data("existing".utf8).write(to: config.appendingPathComponent("configuration.yaml"))

        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .existing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["config"])
        XCTAssertEqual(try String(contentsOf: config.appendingPathComponent("configuration.yaml"), encoding: .utf8),
                       "existing")
    }

    func testInterruptedInitializationRemainsIsolatedUntilSelectionIsPersisted() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)
        try SupervisorSetup.prepareConfiguration(directory: directory)
        try SupervisorSetup.prepareConfiguration(directory: directory)
        let configuration = directory.appendingPathComponent("config/configuration.yaml")
        XCTAssertEqual(try String(contentsOf: configuration, encoding: .utf8), "default_config:\nhassio:\n")
        let storage = directory.appendingPathComponent("config/.storage")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)
        XCTAssertThrowsError(try SupervisorSetup.finish(directory: directory))
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)

        let backup = storage.appendingPathComponent("backup")
        let wrongSelection = #"{"version":1,"minor_version":9,"key":"backup","data":{"config":{"create_backup":{"agent_ids":[]}}}}"#
        try Data(wrongSelection.utf8).write(to: backup)
        XCTAssertThrowsError(try SupervisorSetup.finish(directory: directory))
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)

        let selected = #"{"version":1,"minor_version":9,"key":"backup","data":{"config":{"create_backup":{"agent_ids":["hassio.local"]}}}}"#
        try Data(selected.utf8).write(to: backup)
        try SupervisorSetup.finish(directory: directory)
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .ready)
        XCTAssertThrowsError(try SupervisorSetup.finish(directory: directory))
        XCTAssertThrowsError(try SupervisorSetup.prepareConfiguration(directory: directory))
    }

    func testInterruptedConfigurationDoesNotOverwriteUnexpectedFiles() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)
        try SupervisorSetup.prepareConfiguration(directory: directory)
        let configuration = directory.appendingPathComponent("config/configuration.yaml")
        try Data("changed".utf8).write(to: configuration)
        XCTAssertThrowsError(try SupervisorSetup.prepareConfiguration(directory: directory))
        XCTAssertEqual(try Data(contentsOf: configuration), Data("changed".utf8))
    }

    func testInitializationCreatesSeparateConfigurationAndSSLDirectories() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)
        try SupervisorSetup.prepareConfiguration(directory: directory)
        try SupervisorSetup.prepareConfiguration(directory: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ssl").path))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("config/configuration.yaml")),
                       Data("default_config:\nhassio:\n".utf8))
    }

    func testInvalidAndSymlinkStateFailClosed() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("supervisor.plist")
        try Data(#"{"version":2,"state":"ready"}"#.utf8).write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        XCTAssertThrowsError(try SupervisorSetup.prepare(directory: directory))
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.createSymbolicLink(atPath: marker.path, withDestinationPath: "/dev/null")
        XCTAssertThrowsError(try SupervisorSetup.prepare(directory: directory))
    }

    func testOptionsAndSetupStateShareSupervisorPlist() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)
        let options = SupervisorSetup.Options(
            timezone: "Australia/Sydney", country: "AU", corePort: 8443, coreSSL: true
        )
        try SupervisorSetup.saveOptions(options, directory: directory)
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)
        XCTAssertEqual(try SupervisorSetup.readOptions(directory: directory), options)

        try SupervisorSetup.prepareConfiguration(directory: directory)
        let storage = directory.appendingPathComponent("config/.storage")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let selected = #"{"version":1,"minor_version":9,"key":"backup","data":{"config":{"create_backup":{"agent_ids":["hassio.local"]}}}}"#
        try Data(selected.utf8).write(to: storage.appendingPathComponent("backup"))
        try SupervisorSetup.finish(directory: directory)

        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .ready)
        XCTAssertEqual(try SupervisorSetup.readOptions(directory: directory), options)
    }

    func testGuestFenceOptionsAndSetupStateShareSupervisorPlist() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)
        let boot = UUID()
        let fence = SupervisorGuestFence(directory: directory, boot: boot)
        try fence.begin()
        XCTAssertEqual(try fence.inspect(), .active)

        let options = SupervisorSetup.Options(timezone: "Australia/Brisbane", country: "AU", corePort: 8123)
        try SupervisorSetup.saveOptions(options, directory: directory)
        XCTAssertEqual(try fence.inspect(), .active)

        try SupervisorSetup.saveCoreImage(version: "2026.12.3", digest: "sha256:abc", directory: directory)
        XCTAssertEqual(try fence.inspect(), .active)

        try SupervisorSetup.prepareConfiguration(directory: directory)
        let storage = directory.appendingPathComponent("config/.storage")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let selected = #"{"version":1,"minor_version":9,"key":"backup","data":{"config":{"create_backup":{"agent_ids":["hassio.local"]}}}}"#
        try Data(selected.utf8).write(to: storage.appendingPathComponent("backup"))
        try SupervisorSetup.finish(directory: directory)
        XCTAssertEqual(try fence.inspect(), .active)

        try fence.clear(expectedBoot: boot)
        XCTAssertEqual(try fence.inspect(), .clear)
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .ready)
        let saved = try SupervisorSetup.readOptions(directory: directory)
        XCTAssertEqual(saved.timezone, "Australia/Brisbane")
        XCTAssertEqual(saved.coreVersion, "2026.12.3")
        XCTAssertEqual(saved.coreImageDigest, "sha256:abc")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("supervisor-guests.plist").path
        ))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }
}
