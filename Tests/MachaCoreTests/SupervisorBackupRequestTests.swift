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
        XCTAssertEqual(encoded["include_homeassistant"] as? Bool, true)
        XCTAssertEqual(encoded["compressed"] as? Bool, true)
        XCTAssertEqual(encoded["folders"] as? [String], ["ssl"])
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
        XCTAssertTrue(request.includeSSL)
        XCTAssertTrue(request.background)
        let input = try request.archiveInput(slug: "abcd1234", date: Date(timeIntervalSince1970: 0))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
        XCTAssertTrue(encoded["password"] is NSNull)
    }

    func testSupportsDefaultsLegacyFoldersSingleLocationAndArbitraryExtra() throws {
        let minimal = try JSONDecoder().decode(
            SupervisorBackupRequest.self,
            from: Data(#"{"homeassistant":true}"#.utf8)
        )
        XCTAssertEqual(minimal.name, "Backup")
        XCTAssertFalse(minimal.background)
        XCTAssertFalse(minimal.includeSSL)
        XCTAssertTrue(minimal.includeDatabase)
        XCTAssertEqual(minimal.locations, [.local])
        let minimalInput = try minimal.archiveInput(slug: "abcd1234", date: Date(timeIntervalSince1970: 0))
        let minimalEncoded = try XCTUnwrap(JSONSerialization.jsonObject(with: minimalInput) as? [String: Any])
        XCTAssertEqual(minimalEncoded["folders"] as? [String], [])

        let legacy = try JSONDecoder().decode(
            SupervisorBackupRequest.self,
            from: Data(
                """
                {"folders":["homeassistant"],"location":null,
                 "extra":{"nested":{"count":3,"ratio":1.5,"tags":["a",null,true]}}}
                """.utf8)
        )
        XCTAssertEqual(legacy.locations, [.local])
        XCTAssertFalse(legacy.includeSSL)
        let legacyInput = try legacy.archiveInput(slug: "abcd1234", date: Date(timeIntervalSince1970: 0))
        let legacyEncoded = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyInput) as? [String: Any])
        let extra = try XCTUnwrap(legacyEncoded["extra"] as? [String: Any])
        let nested = try XCTUnwrap(extra["nested"] as? [String: Any])
        XCTAssertEqual(nested["count"] as? Int, 3)

        for (locJSON, expected) in [
            (#""""#, SupervisorBackupLocation.local),
            (#"".local""#, .local),
            (#"".cloud_backup""#, .cloud),
            ("null", .local),
            ("[null]", .local),
            (#"[""]"#, .local),
        ] {
            let decoded = try JSONDecoder().decode(
                SupervisorBackupRequest.self,
                from: Data(#"{"homeassistant":true,"location":\#(locJSON)}"#.utf8)
            )
            XCTAssertEqual(decoded.locations, [expected], "Failed for location \(locJSON)")
        }
    }

    func testSupportsAllFoldersUncompressedFolderOnlyAndFullBackup() throws {
        let folderOnly = try JSONDecoder().decode(
            SupervisorBackupRequest.self,
            from: Data(
                """
                {"name":"Folders only","compressed":false,"homeassistant":false,
                 "folders":["share","media","addons/local","addon_configs"]}
                """.utf8)
        )
        XCTAssertEqual(folderOnly.type, .partial)
        XCTAssertFalse(folderOnly.compressed)
        XCTAssertFalse(folderOnly.includeHomeAssistant)
        XCTAssertEqual(folderOnly.folders, [.share, .media, .addonsLocal, .addonConfigs])

        let decoder = JSONDecoder()
        decoder.userInfo[.supervisorBackupType] = SupervisorBackupType.full
        let full = try decoder.decode(
            SupervisorBackupRequest.self,
            from: Data(#"{"name":"Full","compressed":false,"background":true}"#.utf8)
        )
        XCTAssertEqual(full.type, .full)
        XCTAssertFalse(full.compressed)
        XCTAssertTrue(full.includeHomeAssistant)
        XCTAssertEqual(full.folders, SupervisorBackupFolder.allCases)
        XCTAssertTrue(full.background)
    }

    func testDecodesMultipleLocationsIncludingMounts() throws {
        let json = """
            {"name":"Multi","homeassistant":true,"location":[".local",".cloud_backup","nas_backup"]}
            """
        let request = try JSONDecoder().decode(SupervisorBackupRequest.self, from: Data(json.utf8))
        XCTAssertEqual(request.locations, [.local, .cloud, .mount("nas_backup")])
        XCTAssertTrue(request.locationExplicit)
    }

    func testDecodesAllAddonsFlagAndEmptyName() throws {
        let manualBackupJSON = """
            {"name":"Manual backup","compressed":true,"location":[".local"],
             "homeassistant":true,"folders":["ssl"],"addons":"ALL","background":true,
             "homeassistant_exclude_database":false,
             "extra":{"supervisor.backup_request_date":"2026-12-20T20:40:27+00:00"},
             "filename":"manual_backup_2026-12-20_20.40_27000000.tar"}
            """
        let manual = try JSONDecoder().decode(
            SupervisorBackupRequest.self,
            from: Data(manualBackupJSON.utf8)
        )
        XCTAssertTrue(manual.includeAllAddons)
        XCTAssertTrue(manual.addons.isEmpty)
        XCTAssertTrue(manual.includeHomeAssistant)

        let allOnly = try JSONDecoder().decode(
            SupervisorBackupRequest.self,
            from: Data(#"{"homeassistant":false,"addons":"ALL"}"#.utf8)
        )
        XCTAssertTrue(allOnly.includeAllAddons)
        XCTAssertFalse(allOnly.includeHomeAssistant)

        let v2Decoder = JSONDecoder()
        v2Decoder.userInfo[.supervisorAPIVersion] = SupervisorAPIVersion.v2
        let v2All = try v2Decoder.decode(
            SupervisorBackupRequest.self,
            from: Data(#"{"homeassistant":true,"apps":"ALL"}"#.utf8)
        )
        XCTAssertTrue(v2All.includeAllAddons)
        XCTAssertTrue(v2All.addons.isEmpty)

        let emptyName = try JSONDecoder().decode(
            SupervisorBackupRequest.self,
            from: Data(#"{"name":"","homeassistant":true}"#.utf8)
        )
        XCTAssertEqual(emptyName.name, "Backup")

        XCTAssertThrowsError(
            try JSONDecoder().decode(
                SupervisorBackupRequest.self,
                from: Data(#"{"homeassistant":true,"addons":"NONE"}"#.utf8)
            ))
    }

    func testRejectsUnsupportedScopesAndUnrecognizedFields() throws {
        for extra in [
            #""folders":["ssl","bogus"]"#,
            #""folders":["ssl"],"addons":["../bad"]"#,
            #""folders":["ssl"],"location":[".invalid"]"#,
            #""folders":["ssl"],"location":["bad/mount"]"#,
            #""folders":["ssl"],"unknown":true"#,
        ] {
            let json = """
                {"name":"Test","compressed":true,"homeassistant":true,"background":true,
                 \(extra)\(extra.contains(#""location""#) ? "" : #","location":[".local"]"#)}
                """
            XCTAssertThrowsError(try JSONDecoder().decode(SupervisorBackupRequest.self, from: Data(json.utf8)))
        }
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                SupervisorBackupRequest.self, from: Data(#"{}"#.utf8)
            ))
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                SupervisorBackupRequest.self, from: Data(#"{"homeassistant":false}"#.utf8)
            ))
    }
}
