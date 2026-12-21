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

    func testAcceptsSingleStringNullAndEmptyLocalLocations() async {
        actor Recorder {
            var recorded: [Set<SupervisorBackupLocation>?] = []
            func append(_ locations: Set<SupervisorBackupLocation>?) { recorded.append(locations) }
        }
        let recorder = Recorder()
        let endpoint = SupervisorBackupDeleteEndpoint { slug, locations in
            XCTAssertEqual(slug, "abcd1234")
            await recorder.append(locations)
        }
        for body in [
            "",
            #"{}"#,
            #"{"location":null}"#,
            #"{"location":""}"#,
            #"{"location":".local"}"#,
            #"{"location":".cloud_backup"}"#,
            #"{"location":[null,".cloud_backup"]}"#,
            #"{"location":[""]}"#,
        ] {
            let response = await endpoint.response(to: request(body))
            XCTAssertEqual(response.status, 200, "Expected 200 for \(body)")
        }
        let recorded = await recorder.recorded
        XCTAssertEqual(
            recorded,
            [
                nil,
                nil,
                [.local],
                [.local],
                [.local],
                [.cloud],
                [.local, .cloud],
                [.local],
            ])
    }

    func testRejectsUnsupportedLocationWithoutDeleting() async {
        let endpoint = SupervisorBackupDeleteEndpoint { _, _ in
            XCTFail("Invalid request reached deletion")
        }
        for body in [
            #"{"location":[".invalid"]}"#,
            #"{"location":"bad/name"}"#,
            #"{"location":[]}"#,
            #"{"unknown":true}"#,
        ] {
            let response = await endpoint.response(to: request(body))
            XCTAssertEqual(response.status, 400)
        }
    }

    private func request(_ body: String) -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: "DELETE", target: "/backups/abcd1234", range: nil, body: Data(body.utf8))
    }
}
