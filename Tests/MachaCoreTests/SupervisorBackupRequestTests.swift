import Foundation
import XCTest
@testable import MachaCore

final class SupervisorBackupRequestTests: XCTestCase {
    func testParsesCoreBackupRequestWithoutDiscardingSettings() throws {
        let json = """
        {"name":"My backup","password":"fixture-password","compressed":true,
         "location":[".local"],"homeassistant":true,"folders":["ssl"],"background":true,
         "homeassistant_exclude_database":true,"extra":{"automatic":true,"origin":"test"},
         "filename":"My backup.tar"}
        """
        let request = try JSONDecoder().decode(SupervisorBackupRequest.self, from: Data(json.utf8))
        XCTAssertEqual(request.name, "My backup")
        XCTAssertEqual(request.password, "fixture-password")
        XCTAssertFalse(request.includeDatabase)
        XCTAssertEqual(request.locations, [.local])
        XCTAssertEqual(request.extra, ["automatic": .boolean(true), "origin": .string("test")])
        XCTAssertEqual(request.filename, "My backup.tar")
        let input = try request.archiveInput(slug: "abcd1234", date: Date(timeIntervalSince1970: 0))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
        XCTAssertEqual(encoded["slug"] as? String, "abcd1234")
        XCTAssertEqual(encoded["name"] as? String, request.name)
        XCTAssertEqual(encoded["password"] as? String, request.password)
        XCTAssertEqual(encoded["include_database"] as? Bool, false)
        XCTAssertEqual(encoded["include_ssl"] as? Bool, true)
        XCTAssertEqual((encoded["extra"] as? [String: Any])?["automatic"] as? Bool, true)
    }

    func testSupportsCloudTemporaryLocationAndDatabaseDefault() throws {
        let json = """
        {"name":"Temporary","compressed":true,"location":[".cloud_backup"],
         "homeassistant":true,"folders":["ssl"],"background":true}
        """
        let request = try JSONDecoder().decode(SupervisorBackupRequest.self, from: Data(json.utf8))
        XCTAssertEqual(request.locations, [.cloud])
        XCTAssertTrue(request.includeDatabase)
        let input = try request.archiveInput(slug: "abcd1234", date: Date(timeIntervalSince1970: 0))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
        XCTAssertTrue(encoded["password"] is NSNull)
    }

    func testRejectsUnsupportedScopesAndUnrecognizedFields() throws {
        for extra in [
            #""folders":["ssl","media"]"#,
            #""folders":["ssl"],"addons":["test"]"#,
            #""folders":["ssl"],"location":[".local",".cloud_backup"]"#,
            #""folders":["ssl"],"unknown":true"#
        ] {
            let json = """
            {"name":"Test","compressed":true,"homeassistant":true,"background":true,
             \(extra)\(extra.contains(#""location""#) ? "" : #","location":[".local"]"#)}
            """
            XCTAssertThrowsError(try JSONDecoder().decode(SupervisorBackupRequest.self, from: Data(json.utf8)))
        }
    }
}
