import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorBackupRestoreEndpointTests: XCTestCase {
    func testReturnsRestoreJobForSupportedRequest() async throws {
        let job = SupervisorJob(id: UUID(), kind: .restore, created: Date(), version: 1,
                                state: .running, reference: nil, error: nil)
        let endpoint = SupervisorBackupRestoreEndpoint { slug, options in
            XCTAssertEqual(slug, "abcd1234")
            XCTAssertEqual(options.location, .cloud)
            XCTAssertTrue(options.restoreSSL)
            return job
        }
        let response = await endpoint.response(to: request(
            "/backups/abcd1234/restore/partial",
            #"{"background":true,"homeassistant":true,"folders":["ssl"],"location":".cloud_backup"}"#
        ))
        XCTAssertEqual(response.status, 200)
        guard case .data(let data) = response.body else { return XCTFail("Expected JSON response") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(object["data"] as? [String: Any])
        XCTAssertEqual(result["job_id"] as? String, job.id.uuidString.lowercased())
    }

    func testRejectsInvalidIdentifiersAndUnsupportedScopes() async {
        let endpoint = SupervisorBackupRestoreEndpoint { _, _ in throw POSIXError(.ENOENT) }
        let missing = await endpoint.response(to: request(
            "/backups/abcd1234/restore/partial", #"{"background":true,"homeassistant":true}"#
        ))
        XCTAssertEqual(missing.status, 404)
        let badSlug = await endpoint.response(to: request(
            "/backups/../../restore/partial", #"{"background":true,"homeassistant":true}"#
        ))
        XCTAssertEqual(badSlug.status, 404)
        let unsupported = await endpoint.response(to: request(
            "/backups/abcd1234/restore/partial",
            #"{"background":true,"homeassistant":true,"folders":["media"]}"#
        ))
        XCTAssertEqual(unsupported.status, 400)
    }

    private func request(_ target: String, _ body: String) -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: "POST", target: target, range: nil, body: Data(body.utf8))
    }
}
