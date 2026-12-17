import Containerization
import Foundation
import XCTest
@testable import MachaCore

final class ArchiveHelperTests: XCTestCase {
    private struct Discard: Writer {
        func write(_ data: Data) throws {}
        func close() throws {}
    }

    func testRequestIsSentOnlyThroughStdinAndBounded() async throws {
        let request = Data("{\"password\":\"synthetic-only\"}".utf8)
        let digest = "sha256:4003b64579a9a0a585f141ae49a4213d92fa808af47813c8ea7f40bffeba824f"
        let configuration = try ArchiveHelper.process(imageDigest: digest, request: request,
                                                       output: Discard(), errors: Discard())
        XCTAssertFalse(configuration.arguments.joined().contains("synthetic-only"))
        XCTAssertFalse(configuration.environmentVariables.joined().contains("synthetic-only"))
        let input = try XCTUnwrap(configuration.stdin)
        var received = Data()
        for await chunk in input.stream() { received.append(chunk) }
        XCTAssertEqual(received, request)
        XCTAssertThrowsError(try ArchiveHelper.process(imageDigest: digest,
                                                        request: Data(repeating: 0, count: 65_537),
                                                        output: Discard(), errors: Discard()))
        XCTAssertThrowsError(try ArchiveHelper.process(imageDigest: "sha256:unsupported", request: request,
                                                        output: Discard(), errors: Discard()))
    }

    func testHelperRejectsUnsafeInputAndCleansUpFailures() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("ArchiveHelper.py")
        try ArchiveHelper.source().write(to: helper, atomically: true, encoding: .utf8)
        let harness = try XCTUnwrap(Bundle.module.url(forResource: "ArchiveHelperHarness", withExtension: "py"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [harness.path, helper.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }

    func testCoreInitializerDoesNotOverwriteExistingBackupSelection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("CoreControl.py")
        try ArchiveHelper.coreControlSource().write(to: helper, atomically: true, encoding: .utf8)
        let harness = try XCTUnwrap(Bundle.module.url(forResource: "CoreControlHarness", withExtension: "py"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [harness.path, helper.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }

    func testRestoreValidatorRejectsUnsafeArchives() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("RestoreValidator.py")
        try ArchiveHelper.restoreValidatorSource().write(to: helper, atomically: true, encoding: .utf8)
        let harness = try XCTUnwrap(Bundle.module.url(forResource: "RestoreValidatorHarness", withExtension: "py"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [harness.path, helper.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }

    func testRestoreHelperProtectsReservedFilesAndCleansUp() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("RestoreHelper.py")
        try ArchiveHelper.restoreSource().write(to: helper, atomically: true, encoding: .utf8)
        let harness = try XCTUnwrap(Bundle.module.url(forResource: "RestoreHelperHarness", withExtension: "py"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [harness.path, helper.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }

    func testMetadataInspectionRejectsIncompleteAndUnsupportedArchives() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("BackupMetadata.py")
        try ArchiveHelper.metadataSource().write(to: helper, atomically: true, encoding: .utf8)
        let harness = try XCTUnwrap(Bundle.module.url(forResource: "BackupMetadataHarness", withExtension: "py"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [harness.path, helper.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }
}
