import Foundation
import XCTest
@testable import MachaCore

final class SupervisorAppOptionsTests: XCTestCase {
    func testNestedOptionsAreValidatedAgainstSchema() throws {
        let schema: [String: Any] = [
            "accounts": [["user": "str", "password": "password", "active": "bool?"]],
            "port": "int(1,65535)", "mode": "list(one|two)", "enabled": "bool"
        ]
        let valid: [String: Any] = [
            "accounts": [["user": "example", "password": "value"]],
            "port": 1883, "mode": "one", "enabled": true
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
        let schema = try XCTUnwrap(SupervisorAppOptions.uiSchema([
            "password": "password?", "port": "int(1,65535)", "mode": "list(one|two)"
        ]))
        let password = try XCTUnwrap(schema.first { $0["name"] as? String == "password" })
        XCTAssertEqual(password["format"] as? String, "password")
        XCTAssertEqual(password["optional"] as? Bool, true)
        let port = try XCTUnwrap(schema.first { $0["name"] as? String == "port" })
        XCTAssertEqual(port["lengthMax"] as? Double, 65535)
        let mode = try XCTUnwrap(schema.first { $0["name"] as? String == "mode" })
        XCTAssertEqual(mode["options"] as? [String], ["one", "two"])
    }
}
