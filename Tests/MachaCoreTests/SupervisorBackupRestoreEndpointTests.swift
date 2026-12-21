import Foundation
import XCTest

@testable import MachaCore

@MainActor
final class SupervisorBackupRestoreEndpointTests: XCTestCase {
    func testReturnsRestoreJobForSupportedRequest() async throws {
        let job = SupervisorJob(
            id: UUID(), kind: .restore, created: Date(), version: 1,
            state: .running, reference: nil, error: nil)
        let endpoint = SupervisorBackupRestoreEndpoint { slug, options in
            XCTAssertEqual(slug, "abcd1234")
            XCTAssertEqual(options.location, .cloud)
            XCTAssertTrue(options.restoreSSL)
            return job
        }
        let response = await endpoint.response(
            to: request(
                "/backups/abcd1234/restore/partial",
                #"{"background":true,"homeassistant":true,"folders":["ssl"],"location":".cloud_backup"}"#
            ))
        XCTAssertEqual(response.status, 200)
        guard case .data(let data) = response.body else { return XCTFail("Expected JSON response") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(object["data"] as? [String: Any])
        let jobID = try XCTUnwrap(result["job_id"] as? String)
        XCTAssertEqual(jobID, job.hexID)
        XCTAssertFalse(jobID.contains("-"))
        XCTAssertEqual(jobID.count, 32)
    }

    func testSynchronousRestoreReturnsCompletedJobID() async throws {
        let completed = SupervisorJob(
            id: UUID(), kind: .restore, created: Date(), version: 1,
            state: .succeeded, reference: nil, error: nil)
        let endpoint = SupervisorBackupRestoreEndpoint { slug, options in
            XCTAssertEqual(slug, "abcd1234")
            XCTAssertFalse(options.background)
            XCTAssertEqual(options.location, .local)
            return completed
        }
        let response = await endpoint.response(
            to: request(
                "/backups/abcd1234/restore/partial",
                #"{"background":false,"homeassistant":true,"location":null}"#
            ))
        XCTAssertEqual(response.status, 200)
        guard case .data(let data) = response.body else { return XCTFail("Expected JSON response") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(object["data"] as? [String: Any])
        XCTAssertEqual(result["job_id"] as? String, completed.hexID)
    }

    func testReturnedJobIDIsQueryableViaJobEndpoint() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let restoreEndpoint = SupervisorBackupRestoreEndpoint { _, _ in try await jobs.start(.restore) }
        let jobEndpoint = SupervisorJobEndpoint(jobs: jobs)
        let restoreResponse = await restoreEndpoint.response(
            to: request(
                "/backups/abcd1234/restore/partial", #"{"background":true,"homeassistant":true}"#
            ))
        XCTAssertEqual(restoreResponse.status, 200)
        guard case .data(let data) = restoreResponse.body else { return XCTFail("Expected JSON response") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(object["data"] as? [String: Any])
        let jobID = try XCTUnwrap(result["job_id"] as? String)

        let lookup = await jobEndpoint.response(
            to: SupervisorHTTPRequest(
                method: "GET", target: "/jobs/\(jobID)", range: nil, body: Data()
            ))
        XCTAssertEqual(lookup.status, 200)
    }

    func testRejectsInvalidIdentifiersAndUnsupportedScopes() async {
        let endpoint = SupervisorBackupRestoreEndpoint { _, _ in throw POSIXError(.ENOENT) }
        let missing = await endpoint.response(
            to: request(
                "/backups/abcd1234/restore/partial", #"{"background":true,"homeassistant":true}"#
            ))
        XCTAssertEqual(missing.status, 404)
        let badSlug = await endpoint.response(
            to: request(
                "/backups/../../restore/partial", #"{"background":true,"homeassistant":true}"#
            ))
        XCTAssertEqual(badSlug.status, 404)
        let unsupported = await endpoint.response(
            to: request(
                "/backups/abcd1234/restore/partial",
                #"{"background":true,"homeassistant":true,"folders":["bogus"]}"#
            ))
        XCTAssertEqual(unsupported.status, 400)
    }

    func testFullRestoreRouteAcceptsEmptyBodyAndRoutesFullType() async throws {
        actor Capture {
            var lastSlug: String?
            var lastRequest: SupervisorRestoreRequest?
            func set(_ slug: String, _ request: SupervisorRestoreRequest) {
                lastSlug = slug
                lastRequest = request
            }
        }
        let capture = Capture()
        let endpoint = SupervisorBackupRestoreEndpoint { slug, options in
            await capture.set(slug, options)
            return SupervisorJob(
                id: UUID(), kind: .restore, created: Date(), version: 1,
                state: .succeeded, reference: nil, error: nil)
        }
        let response = await endpoint.response(to: request("/backups/abcd1234/restore/full", ""))
        XCTAssertEqual(response.status, 200)
        let slug = await capture.lastSlug
        let lastRequest = await capture.lastRequest
        let captured = try XCTUnwrap(lastRequest)
        XCTAssertEqual(slug, "abcd1234")
        XCTAssertEqual(captured.type, .full)
        XCTAssertTrue(captured.restoreHomeAssistant)
    }

    private func request(_ target: String, _ body: String) -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: "POST", target: target, range: nil, body: Data(body.utf8))
    }
}
