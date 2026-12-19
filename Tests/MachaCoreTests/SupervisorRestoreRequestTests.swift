import Foundation
import XCTest
@testable import MachaCore

final class SupervisorRestoreRequestTests: XCTestCase {
    func testParsesRequestedSSLAndLocation() throws {
        let data = Data("""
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

    func testRejectsUnsupportedScopes() throws {
        for field in [#""folders":["media"]"#, #""addons":["example"]"#, #""unknown":true"#] {
            let data = Data("""
            {"background":true,"homeassistant":true,\(field)}
            """.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(SupervisorRestoreRequest.self, from: data))
        }
    }
}
