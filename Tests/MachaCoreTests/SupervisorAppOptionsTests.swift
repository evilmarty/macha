import Foundation
import XCTest

@testable import MachaCore

final class SupervisorAppOptionsTests: XCTestCase {
    func testNestedOptionsAreValidatedAgainstSchema() throws {
        let schema: [String: Any] = [
            "accounts": [["user": "str", "password": "password", "active": "bool?"]],
            "port": "int(1,65535)", "mode": "list(one|two)", "enabled": "bool",
        ]
        let valid: [String: Any] = [
            "accounts": [["user": "example", "password": "value"]],
            "port": 1883, "mode": "one", "enabled": true,
        ]
        XCTAssertNoThrow(try SupervisorAppOptions.validate(valid, schema: schema))
        var invalid = valid
        invalid["port"] = 65536
        XCTAssertThrowsError(try SupervisorAppOptions.validate(invalid, schema: schema))
        invalid = valid
        invalid["enabled"] = 1
        XCTAssertThrowsError(try SupervisorAppOptions.validate(invalid, schema: schema))
        invalid = valid
        invalid["accounts"] = [["user": "example"]]
        XCTAssertThrowsError(try SupervisorAppOptions.validate(invalid, schema: schema))
        var withUnknown = valid
        withUnknown["unexpected"] = "value"
        withUnknown["accounts"] = [["user": "example", "password": "value", "extra": 123]]
        let sanitized = try SupervisorAppOptions.validate(withUnknown, schema: schema)
        XCTAssertNil(sanitized["unexpected"])
        let accounts = try XCTUnwrap(sanitized["accounts"] as? [[String: Any]])
        XCTAssertNil(accounts.first?["extra"])
        XCTAssertEqual(accounts.first?["user"] as? String, "example")
        invalid = valid
        invalid["accounts"] = [["user": "!secret account", "password": "value"]]
        XCTAssertThrowsError(try SupervisorAppOptions.validate(invalid, schema: schema))
    }

    func testSchemaMapsOptionsForFrontend() throws {
        let schema = try XCTUnwrap(
            SupervisorAppOptions.uiSchema([
                "password": "password?", "port": "int(1,65535)", "mode": "list(one|two)",
            ]))
        let password = try XCTUnwrap(schema.first { $0["name"] as? String == "password" })
        XCTAssertEqual(password["format"] as? String, "password")
        XCTAssertEqual(password["optional"] as? Bool, true)
        let port = try XCTUnwrap(schema.first { $0["name"] as? String == "port" })
        XCTAssertEqual(port["lengthMax"] as? Double, 65535)
        let mode = try XCTUnwrap(schema.first { $0["name"] as? String == "mode" })
        XCTAssertEqual(mode["options"] as? [String], ["one", "two"])
    }

    func testDeviceOptionTypeMapsAndValidates() throws {
        let schema: [String: Any] = [
            "serial": "device(subsystem=tty)",
            "optional_dev": "device?",
        ]
        let ui = try XCTUnwrap(SupervisorAppOptions.uiSchema(schema))
        let serial = try XCTUnwrap(ui.first { $0["name"] as? String == "serial" })
        XCTAssertEqual(serial["type"] as? String, "string")
        XCTAssertEqual(serial["required"] as? Bool, true)
        let opt = try XCTUnwrap(ui.first { $0["name"] as? String == "optional_dev" })
        XCTAssertEqual(opt["type"] as? String, "string")
        XCTAssertEqual(opt["optional"] as? Bool, true)

        XCTAssertNoThrow(try SupervisorAppOptions.validate(["serial": "/dev/ttyUSB0"], schema: schema))
        XCTAssertNoThrow(
            try SupervisorAppOptions.validate(
                ["serial": "/dev/ttyUSB0", "optional_dev": "/dev/hidraw0"], schema: schema
            ))
        XCTAssertNoThrow(
            try SupervisorAppOptions.validate(
                ["serial": "/dev/serial/by-id/usb-Nabu_Casa_SkyConnect-if00"], schema: schema
            ))
        XCTAssertThrowsError(try SupervisorAppOptions.validate(["serial": "ttyUSB0"], schema: schema))
        XCTAssertThrowsError(try SupervisorAppOptions.validate(["serial": "/"], schema: schema))
        XCTAssertThrowsError(try SupervisorAppOptions.validate(["serial": "/dev/serial/../etc/passwd"], schema: schema))
        XCTAssertThrowsError(try SupervisorAppOptions.validate(["serial": "/dev/tty\n0"], schema: schema))
        XCTAssertNil(SupervisorAppOptions.uiSchema(["bad": "device()"]))
    }

    func testSecretReferencesValidatePreserveAndResolve() throws {
        let secrets: [String: Any] = [
            "api_user": "alice",
            "api_pass": "s3cr3t!",
            "api_port": 8443,
        ]
        let schema: [String: Any] = [
            "user": "str",
            "password": "password",
            "port": "port",
            "nested": [["token": "password"]],
        ]
        let options: [String: Any] = [
            "user": "!secret api_user",
            "password": "!secret api_pass",
            "port": "!secret api_port",
            "nested": [["token": "!secret api_pass"]],
        ]
        let validated = try SupervisorAppOptions.validate(options, schema: schema) { secrets[$0] }
        XCTAssertEqual(validated["user"] as? String, "!secret api_user")
        XCTAssertEqual(validated["port"] as? String, "!secret api_port")

        let resolved = try SupervisorAppOptions.resolveSecrets(in: validated) { secrets[$0] }
        XCTAssertEqual(resolved["user"] as? String, "alice")
        XCTAssertEqual(resolved["password"] as? String, "s3cr3t!")
        XCTAssertEqual(resolved["port"] as? Int, 8443)
        let nested = try XCTUnwrap(resolved["nested"] as? [[String: Any]])
        XCTAssertEqual(nested.first?["token"] as? String, "s3cr3t!")

        let encoded = try JSONSerialization.data(withJSONObject: validated, options: [.sortedKeys])
        let resolvedData = try SupervisorAppOptions.resolveSecrets(in: encoded) { secrets[$0] }
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: resolvedData) as? [String: Any])
        XCTAssertEqual(decoded["password"] as? String, "s3cr3t!")

        // Type mismatch on resolved secret fails validation
        XCTAssertThrowsError(
            try SupervisorAppOptions.validate(
                [
                    "user": "!secret api_user", "password": "!secret api_pass", "port": "!secret api_user",
                    "nested": [["token": "!secret api_pass"]],
                ],
                schema: schema
            ) { secrets[$0] })

        // Missing secret fails validation
        XCTAssertThrowsError(
            try SupervisorAppOptions.validate(
                [
                    "user": "!secret missing_key", "password": "!secret api_pass", "port": 8080,
                    "nested": [["token": "ok"]],
                ],
                schema: schema
            ) { secrets[$0] })
    }

    func testPwnedPasswordExtractionAndRangeCheck() async throws {
        let secrets: [String: Any] = ["pw": "password123"]
        let schema: [String: Any] = [
            "user": "str",
            "password": "password",
            "accounts": [["secret": "password"]],
        ]
        let options: [String: Any] = [
            "user": "admin",
            "password": "!secret pw",
            "accounts": [["secret": "unique-safe-value"]],
        ]
        let passwords = SupervisorAppOptions.passwordValues(in: options, schema: schema) { secrets[$0] }
        XCTAssertEqual(passwords, ["unique-safe-value", "password123"])

        let hash = SupervisorPwnedCheck.sha1Hex("password123")
        let expectedPrefix = String(hash.prefix(5))
        let expectedSuffix = String(hash.dropFirst(5))

        let matched = await SupervisorPwnedCheck.isPwned(["password123"]) { prefix in
            XCTAssertEqual(prefix, expectedPrefix)
            return "00000000000000000000000000000000000:0\r\n\(expectedSuffix):42\r\n"
        }
        XCTAssertTrue(matched)

        let zeroCount = await SupervisorPwnedCheck.isPwned(["password123"]) { _ in
            "\(expectedSuffix):0\r\n"
        }
        XCTAssertFalse(zeroCount)

        let offline = await SupervisorPwnedCheck.isPwned(["password123"]) { _ in
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertFalse(offline)
    }
}
