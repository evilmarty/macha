import Foundation
import XCTest
@testable import MachaCore

final class SupervisorAppDefinitionTests: XCTestCase {
    func testResolvesImageOptionsPermissionsAndPorts() throws {
        let definition = try SupervisorAppDefinition(slug: "core_example", configuration: [
            "version": "1.2.3", "arch": ["aarch64"], "image": "ghcr.io/example/{arch}-app",
            "options": ["enabled": true], "hassio_api": true, "homeassistant_api": true,
            "environment": ["EXAMPLE": "enabled"], "ports": ["1234/tcp": 4321, "1235/tcp": NSNull()]
        ])
        XCTAssertEqual(definition.image, "ghcr.io/example/aarch64-app:1.2.3")
        XCTAssertEqual(definition.ports, [.init(host: 4321, guest: 1234)])
        XCTAssertEqual(definition.environment["EXAMPLE"], "enabled")
        XCTAssertTrue(definition.supervisorAPI)
        XCTAssertTrue(definition.homeAssistantAPI)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: definition.options) as? [String: Bool],
                       ["enabled": true])
    }

    func testRejectsUnsupportedCapabilitiesAndInvalidPortMappings() throws {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]
        for (field, value) in [
            ("host_network", true as Any), ("devices", ["/dev/tty0"] as Any),
            ("map", ["config"] as Any), ("hassio_role", "admin" as Any),
            ("ports", ["53/udp": 53] as Any), ("homeassistant_api_proxy", false as Any)
        ] {
            var config = base
            config[field] = value
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: config), field)
        }
        var invalid = base
        invalid["ports"] = ["1234/tcp": true]
        XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: invalid))
        invalid = base
        invalid["environment"] = ["SUPERVISOR_TOKEN": "override"]
        XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: invalid))
    }

    func testRejectsUnsupportedImageAndArchitecture() {
        XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: [
            "version": "1", "arch": ["amd64"], "image": "ghcr.io/example/app"
        ]))
        XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: [
            "version": "1", "arch": ["aarch64"]
        ]))
        XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "/"
        ]))
    }
}
