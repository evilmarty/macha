import Foundation
import XCTest
@testable import MachaCore

final class SupervisorAppRegistryTests: XCTestCase {
    func testReplaceAndUnregisterAreDurableAndRejectRunningApps() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = SupervisorAppRecord(slug: "core_example", image: "example:1",
                                           imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                           version: "1", options: Data("{}".utf8), state: .stopped)
        let replacement = SupervisorAppRecord(slug: original.slug, image: "example:2",
                                              imageDigest: "sha256:" + String(repeating: "b", count: 64),
                                              version: "2", options: original.options, state: .stopped)
        do {
            let registry = try SupervisorAppRegistry(directory: directory)
            try await registry.register(original)
            try await registry.setState(.starting, for: original.slug)
            try await registry.setState(.running, for: original.slug)
            do {
                try await registry.replace(replacement)
                XCTFail("Running apps cannot be replaced")
            } catch SupervisorAppRegistryError.invalidTransition {}
            do {
                try await registry.unregister(original.slug)
                XCTFail("Running apps cannot be removed")
            } catch SupervisorAppRegistryError.invalidTransition {}
            try await registry.setState(.stopping, for: original.slug)
            try await registry.setState(.stopped, for: original.slug)
            try await registry.replace(replacement)
        }
        do {
            let registry = try SupervisorAppRegistry(directory: directory)
            let saved = try await registry.get(original.slug)
            XCTAssertEqual(saved, replacement)
            try await registry.unregister(original.slug)
        }
        let registry = try SupervisorAppRegistry(directory: directory)
        let removed = try await registry.get(original.slug)
        XCTAssertNil(removed)
    }

    func testPersistsAndRecoversInterruptedApps() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = SupervisorAppRecord(slug: "core_example", image: "ghcr.io/example/app:1",
                                         imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                         version: "1", options: Data(#"{"enabled":true}"#.utf8),
                                         state: .stopped)
        do {
            let registry = try SupervisorAppRegistry(directory: directory)
            try await registry.register(record)
            try await registry.setState(.starting, for: record.slug)
            try await registry.setState(.running, for: record.slug)
        }
        let registry = try SupervisorAppRegistry(directory: directory)
        let before = try await registry.all()
        XCTAssertEqual(before.first?.state, .running)
        try await registry.recoverAfterGuestsStopped()
        let recovered = try await registry.all()
        XCTAssertEqual(recovered.first?.state, .interrupted)
        XCTAssertEqual(recovered.first?.options, record.options)
    }

    func testRejectsInvalidOrDuplicateRecords() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory)
        let invalid = SupervisorAppRecord(slug: "../escape", image: "image",
                                          imageDigest: "sha256:" + String(repeating: "a", count: 64), version: "1",
                                          options: Data("{}".utf8), state: .stopped)
        do {
            try await registry.register(invalid)
            XCTFail("Expected invalid slug to be rejected")
        } catch SupervisorAppRegistryError.invalidRecord {}
        let invalidOptions = SupervisorAppRecord(slug: "core_test", image: "image",
                                                 imageDigest: "sha256:" + String(repeating: "a", count: 64), version: "1",
                                                 options: Data("[]".utf8), state: .stopped)
        do {
            try await registry.register(invalidOptions)
            XCTFail("Expected invalid options to be rejected")
        } catch SupervisorAppRegistryError.invalidRecord {}
        let valid = SupervisorAppRecord(slug: "core_test", image: "image",
                                        imageDigest: "sha256:" + String(repeating: "a", count: 64), version: "1",
                                        options: Data("{}".utf8), state: .stopped)
        try await registry.register(valid)
        do {
            try await registry.setState(.running, for: valid.slug)
            XCTFail("Expected invalid transition to be rejected")
        } catch SupervisorAppRegistryError.invalidTransition {}
        do {
            try await registry.register(valid)
            XCTFail("Expected duplicate to be rejected")
        } catch SupervisorAppRegistryError.duplicate {}
    }

    func testProtectedAndSystemOptionsPersistAndValidate() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = SupervisorAppRecord(slug: "core_example", image: "ghcr.io/example/app:1",
                                         imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                         version: "1", options: Data("{}".utf8), state: .stopped)
        do {
            let registry = try SupervisorAppRegistry(directory: directory)
            try await registry.register(record)
            try await registry.setProtected(false, for: record.slug)
            try await registry.setSystemOptions(systemManaged: true, configEntry: "entry-123", for: record.slug)
        }
        do {
            let registry = try SupervisorAppRegistry(directory: directory)
            let saved = try await registry.get(record.slug)
            XCTAssertEqual(saved?.protected, false)
            XCTAssertEqual(saved?.systemManaged, true)
            XCTAssertEqual(saved?.systemManagedConfigEntry, "entry-123")
            try await registry.setSystemOptions(systemManaged: false, configEntry: "ignored", for: record.slug)
            let cleared = try await registry.get(record.slug)
            XCTAssertEqual(cleared?.systemManaged, false)
            XCTAssertNil(cleared?.systemManagedConfigEntry)
            do {
                try await registry.setSystemOptions(systemManaged: true, configEntry: "", for: record.slug)
                XCTFail("Empty config entry should be rejected")
            } catch SupervisorAppRegistryError.invalidRecord {}
        }
    }

    func testBootAutoUpdateAndWatchdogPersistAndValidate() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let autoRecord = SupervisorAppRecord(slug: "core_auto", image: "ghcr.io/example/app:1",
                                             imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                             version: "1", options: Data("{}".utf8),
                                             boot: .manual, bootConfig: .auto,
                                             watchdogURL: "http://[HOST]:[PORT:8099]/health",
                                             state: .stopped)
        let manualOnlyRecord = SupervisorAppRecord(slug: "core_manual", image: "ghcr.io/example/app:1",
                                                   imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                                   version: "1", options: Data("{}".utf8),
                                                   boot: .manual, bootConfig: .manualOnly,
                                                   state: .stopped)
        do {
            let registry = try SupervisorAppRegistry(directory: directory)
            try await registry.register(autoRecord)
            try await registry.register(manualOnlyRecord)
            try await registry.configure(autoRecord.slug, boot: .auto, autoUpdate: true, watchdog: true)
            do {
                try await registry.configure(manualOnlyRecord.slug, boot: .auto)
                XCTFail("manual_only app must reject boot=auto")
            } catch SupervisorAppRegistryError.invalidRecord {}
        }
        do {
            let registry = try SupervisorAppRegistry(directory: directory)
            let saved = try await registry.get(autoRecord.slug)
            XCTAssertEqual(saved?.boot, .auto)
            XCTAssertEqual(saved?.bootConfig, .auto)
            XCTAssertEqual(saved?.autoUpdate, true)
            XCTAssertEqual(saved?.watchdog, true)
            XCTAssertEqual(saved?.watchdogURL, "http://[HOST]:[PORT:8099]/health")
        }
    }

    func testConfigurePortsAllowsSamePortAcrossTCPAndUDPAndRejectsCollisions() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = SupervisorAppRecord(slug: "core_dns", image: "ghcr.io/example/dns:1",
                                         imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                         version: "1", options: Data("{}".utf8),
                                         ports: [.init(host: 53, guest: 53, transport: .tcp)],
                                         ingress: .init(port: 8099, entry: "", admin: true),
                                         state: .stopped)
        let registry = try SupervisorAppRegistry(directory: directory)
        try await registry.register(record)
        let updated: [SupervisorAppPort] = [
            .init(host: 5353, guest: 53, transport: .tcp),
            .init(host: 5353, guest: 53, transport: .udp),
            .init(host: 8099, guest: 8099, transport: .udp)
        ]
        try await registry.configure(record.slug, ports: updated)
        let saved = try await registry.get(record.slug)
        XCTAssertEqual(saved?.ports, updated)

        // Duplicate host port on same transport must fail
        do {
            try await registry.configure(record.slug, ports: [
                .init(host: 5353, guest: 53, transport: .tcp),
                .init(host: 5353, guest: 80, transport: .tcp)
            ])
            XCTFail("Duplicate host port on TCP should fail")
        } catch SupervisorAppRegistryError.invalidRecord {}

        // TCP port matching ingress port must fail
        do {
            try await registry.configure(record.slug, ports: [
                .init(host: 8099, guest: 8099, transport: .tcp)
            ])
            XCTFail("TCP guest port colliding with ingress port should fail")
        } catch SupervisorAppRegistryError.invalidRecord {}
    }

    func testRejectsLinkedStateFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("installed.plist").path,
                                                   withDestinationPath: "/dev/null")
        XCTAssertThrowsError(try SupervisorAppRegistry(directory: directory))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }
}
