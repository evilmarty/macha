import Foundation
import XCTest

@testable import MachaCore

final class SupervisorRestoreRequestTests: XCTestCase {
    func testParsesRequestedSSLAndLocation() throws {
        let data = Data(
            """
            {"background":true,"homeassistant":true,"folders":["ssl"],
             "password":"fixture-password","location":".cloud_backup"}
            """.utf8)
        let request = try JSONDecoder().decode(SupervisorRestoreRequest.self, from: data)
        XCTAssertTrue(request.restoreSSL)
        XCTAssertEqual(request.location, .cloud)
        XCTAssertEqual(request.password, "fixture-password")
    }

    func testPreservesSSLWhenNotSelected() throws {
        let data = Data(#"{"background":true,"homeassistant":true}"#.utf8)
        let request = try JSONDecoder().decode(SupervisorRestoreRequest.self, from: data)
        XCTAssertFalse(request.restoreSSL)
        XCTAssertTrue(request.background)
        XCTAssertEqual(request.location, .local)
    }

    func testSupportsSynchronousRestoreLegacyFoldersAndLocalLocationNormalization() throws {
        let syncDefault = try JSONDecoder().decode(
            SupervisorRestoreRequest.self,
            from: Data(#"{"homeassistant":true,"location":""}"#.utf8)
        )
        XCTAssertFalse(syncDefault.background)
        XCTAssertFalse(syncDefault.restoreSSL)
        XCTAssertEqual(syncDefault.location, .local)

        let explicitFalseAndNull = try JSONDecoder().decode(
            SupervisorRestoreRequest.self,
            from: Data(#"{"background":false,"folders":["homeassistant","ssl"],"location":null}"#.utf8)
        )
        XCTAssertFalse(explicitFalseAndNull.background)
        XCTAssertTrue(explicitFalseAndNull.restoreSSL)
        XCTAssertEqual(explicitFalseAndNull.location, .local)
    }

    func testSupportsAllFoldersFolderOnlyAndFullRestore() throws {
        let folderOnly = try JSONDecoder().decode(
            SupervisorRestoreRequest.self,
            from: Data(#"{"homeassistant":false,"folders":["share","media","addons/local","addon_configs"]}"#.utf8)
        )
        XCTAssertEqual(folderOnly.type, .partial)
        XCTAssertFalse(folderOnly.restoreHomeAssistant)
        XCTAssertEqual(folderOnly.folders, [.share, .media, .addonsLocal, .addonConfigs])

        let decoder = JSONDecoder()
        decoder.userInfo[.supervisorBackupType] = SupervisorBackupType.full
        let full = try decoder.decode(
            SupervisorRestoreRequest.self,
            from: Data(#"{"password":"secret","background":true}"#.utf8)
        )
        XCTAssertEqual(full.type, .full)
        XCTAssertTrue(full.restoreHomeAssistant)
        XCTAssertEqual(full.password, "secret")
        XCTAssertTrue(full.background)
    }

    func testRejectsUnsupportedScopes() throws {
        for field in [#""folders":["bogus"]"#, #""addons":["../bad"]"#, #""unknown":true"#] {
            let data = Data(
                """
                {"background":true,"homeassistant":true,\(field)}
                """.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(SupervisorRestoreRequest.self, from: data))
        }
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                SupervisorRestoreRequest.self, from: Data(#"{"homeassistant":false}"#.utf8)
            ))
    }
}
