import Foundation
import XCTest
@testable import MachaCore

final class SupervisorConfigurationLayoutTests: XCTestCase {
    func testConfigurationRequiresPrivateSeparateDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config")
        let ssl = root.appendingPathComponent("ssl")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try SupervisorConfigurationLayout.configuration(directory: root))
        try FileManager.default.createSymbolicLink(at: ssl, withDestinationURL: config)
        XCTAssertThrowsError(try SupervisorConfigurationLayout.configuration(directory: root))
        try FileManager.default.removeItem(at: ssl)
        try FileManager.default.createDirectory(at: ssl, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(try SupervisorConfigurationLayout.configuration(directory: root).path, config.path)
    }
}
