import Containerization
import Foundation
import XCTest
@testable import MachaCore

final class SupervisedCoreConfigurationTests: XCTestCase {
    func testBootstrapIsolatesNetworkAndPreservesImageEntrypoint() throws {
        var config = LinuxContainer.Configuration()
        config.process.arguments = ["/init", "argument"]
        config.process.environmentVariables = ["PATH=/bin", "SUPERVISOR_TOKEN=old", "SETUP_PORT=80"]
        config.process.capabilities.inheritable.append(.netAdmin)
        config.process.capabilities.ambient.append(.netAdmin)
        try SupervisedCoreConfiguration.apply(to: &config, hostSocket: URL(fileURLWithPath: "/tmp/example"),
                                              coreHostSocket: URL(fileURLWithPath: "/tmp/core"),
                                              gateway: "192.0.2.1", imageDigest: ArchiveHelper.supportedImageDigest,
                                              initializing: true)
        XCTAssertEqual(Array(config.process.arguments.suffix(2)), ["/init", "argument"])
        XCTAssertTrue(config.process.arguments[2].contains("link', 'set', 'dev'"))
        XCTAssertTrue(config.process.arguments[2].contains("libc.prctl(24, 12"))
        XCTAssertTrue(config.process.capabilities.bounding.contains(.netAdmin))
        XCTAssertTrue(config.process.capabilities.effective.contains(.netAdmin))
        XCTAssertTrue(config.process.capabilities.permitted.contains(.netAdmin))
        XCTAssertFalse(config.process.capabilities.inheritable.contains(.netAdmin))
        XCTAssertFalse(config.process.capabilities.ambient.contains(.netAdmin))
        XCTAssertTrue(config.process.environmentVariables.contains("PATH=/bin"))
        XCTAssertTrue(config.process.environmentVariables.contains("SETUP_PORT=8123"))
        XCTAssertTrue(config.process.environmentVariables.contains("SUPERVISOR_SOCKET=/tmp/macha-supervisor.sock"))
        XCTAssertFalse(config.process.environmentVariables.contains { $0.hasPrefix("SUPERVISOR_TOKEN=") })
        XCTAssertEqual(config.sockets.count, 2)
        XCTAssertEqual(config.sockets[1].source.path, "/tmp/macha-core.sock")
        XCTAssertEqual(config.sockets[1].destination.path, "/tmp/core")
        guard case .outOf = config.sockets[1].direction else { return XCTFail("Expected Core socket relay") }
    }

    func testNormalBootDoesNotAddNetworkAdministrationCapability() throws {
        var config = LinuxContainer.Configuration()
        config.process.arguments = ["/init"]
        let capabilities = config.process.capabilities.bounding
        try SupervisedCoreConfiguration.apply(to: &config, hostSocket: URL(fileURLWithPath: "/tmp/example"),
                                              coreHostSocket: URL(fileURLWithPath: "/tmp/core"),
                                              gateway: "192.0.2.1", imageDigest: ArchiveHelper.supportedImageDigest,
                                              initializing: false)
        XCTAssertEqual(config.process.arguments, ["/init"])
        XCTAssertEqual(config.process.capabilities.bounding, capabilities)
    }

    func testUnsupportedImageIsRejectedBeforeConfigurationChanges() {
        var config = LinuxContainer.Configuration()
        config.process.arguments = ["/init"]
        config.process.environmentVariables = ["PATH=/bin"]
        XCTAssertThrowsError(try SupervisedCoreConfiguration.apply(
            to: &config, hostSocket: URL(fileURLWithPath: "/tmp/example"),
            coreHostSocket: URL(fileURLWithPath: "/tmp/core"), gateway: "192.0.2.1",
            imageDigest: "sha256:other", initializing: true
        ))
        XCTAssertEqual(config.process.arguments, ["/init"])
        XCTAssertEqual(config.process.environmentVariables, ["PATH=/bin"])
        XCTAssertTrue(config.sockets.isEmpty)
    }
}
