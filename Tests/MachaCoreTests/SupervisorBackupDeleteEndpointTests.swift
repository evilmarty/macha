import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorBackupDeleteEndpointTests: XCTestCase {
    func testDeletesOnlyRequestedLocation() async {
        let endpoint = SupervisorBackupDeleteEndpoint { slug, locations in
            XCTAssertEqual(slug, "abcd1234")
            XCTAssertEqual(locations, [.cloud])
        }
        let response = await endpoint.response(to: request(#"{"location":[".cloud_backup"]}"#))
        XCTAssertEqual(response.status, 200)
    }

    func testRejectsUnsupportedLocationWithoutDeleting() async {
        let endpoint = SupervisorBackupDeleteEndpoint { _, _ in
            XCTFail("Invalid request reached deletion")
        }
        for body in [#"{"location":["unavailable"]}"#, #"{"location":[]}"#, #"{"unknown":true}"#] {
            let response = await endpoint.response(to: request(body))
            XCTAssertEqual(response.status, 400)
        }
    }

    private func request(_ body: String) -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: "DELETE", target: "/backups/abcd1234", range: nil, body: Data(body.utf8))
    }
}
