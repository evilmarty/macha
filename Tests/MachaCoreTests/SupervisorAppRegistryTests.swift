import Foundation
import XCTest
@testable import MachaCore

final class SupervisorAppRegistryTests: XCTestCase {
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

    func testRejectsLinkedStateFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("installed.json").path,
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
