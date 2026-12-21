import Foundation
import XCTest

@testable import MachaCore

@MainActor
final class SupervisorBackupCreateEndpointTests: XCTestCase {
    func testReturnsRunningJobAndPassesOptions() async throws {
        actor Received {
            var request: SupervisorBackupRequest?
            func record(_ request: SupervisorBackupRequest) { self.request = request }
        }
        let received = Received()
        let job = SupervisorJob(
            id: UUID(), kind: .backup, created: Date(), version: 1,
            state: .running, reference: nil, error: nil)
        let endpoint = SupervisorBackupCreateEndpoint { options in
            await received.record(options)
            return job
        }
        let body = Data(
            """
            {"name":"Fixture","password":"fixture-password","compressed":true,"background":true,
             "homeassistant":true,"folders":["ssl"],"location":[".local"]}
            """.utf8)
        let response = await endpoint.response(to: request(body))
        XCTAssertEqual(response.status, 200)
        guard case .data(let data) = response.body else { return XCTFail("Expected JSON response") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(object["data"] as? [String: Any])
        let jobID = try XCTUnwrap(result["job_id"] as? String)
        XCTAssertEqual(jobID, job.hexID)
        XCTAssertFalse(jobID.contains("-"))
        XCTAssertEqual(jobID.count, 32)
        XCTAssertNil(result["slug"])
        let options = await received.request
        XCTAssertEqual(options?.password, "fixture-password")
        XCTAssertEqual(options?.locations, [.local])
    }

    func testSynchronousBackupReturnsJobIDAndSlug() async throws {
        let completed = SupervisorJob(
            id: UUID(), kind: .backup, created: Date(), version: 1,
            state: .succeeded, reference: "abcd1234", error: nil)
        let endpoint = SupervisorBackupCreateEndpoint { options in
            XCTAssertFalse(options.background)
            return completed
        }
        let response = await endpoint.response(to: request(Data(#"{"homeassistant":true}"#.utf8)))
        XCTAssertEqual(response.status, 200)
        guard case .data(let data) = response.body else { return XCTFail("Expected JSON response") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(object["data"] as? [String: Any])
        XCTAssertEqual(result["job_id"] as? String, completed.hexID)
        XCTAssertEqual(result["slug"] as? String, "abcd1234")
    }

    func testReturnedJobIDIsQueryableViaJobEndpoint() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let createEndpoint = SupervisorBackupCreateEndpoint { _ in try await jobs.start(.backup) }
        let jobEndpoint = SupervisorJobEndpoint(jobs: jobs)
        let body = Data(
            #"{"name":"Fixture","compressed":true,"background":true,"homeassistant":true,"folders":["ssl"],"location":[".local"]}"#
                .utf8)
        let createResponse = await createEndpoint.response(to: request(body))
        XCTAssertEqual(createResponse.status, 200)
        guard case .data(let data) = createResponse.body else { return XCTFail("Expected JSON response") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(object["data"] as? [String: Any])
        let jobID = try XCTUnwrap(result["job_id"] as? String)

        let lookup = await jobEndpoint.response(
            to: SupervisorHTTPRequest(
                method: "GET", target: "/jobs/\(jobID)", range: nil, body: Data()
            ))
        XCTAssertEqual(lookup.status, 200)
    }

    func testRejectsUnsupportedScopesAndBusyJobs() async {
        let endpoint = SupervisorBackupCreateEndpoint { _ in throw SupervisorJobError.busy }
        let unsupported = Data(
            """
            {"name":"Fixture","compressed":true,"background":true,
             "homeassistant":true,"folders":["ssl","bogus"],"location":[".local"]}
            """.utf8)
        let rejected = await endpoint.response(to: request(unsupported))
        XCTAssertEqual(rejected.status, 400)
        let valid = Data(
            """
            {"name":"Fixture","compressed":true,"background":true,
             "homeassistant":true,"folders":["ssl","media"],"location":[".local"]}
            """.utf8)
        let busy = await endpoint.response(to: request(valid))
        XCTAssertEqual(busy.status, 409)
    }

    func testManualBackupWithAllAddonsFlagReturnsRunningJob() async throws {
        actor Received {
            var request: SupervisorBackupRequest?
            func record(_ request: SupervisorBackupRequest) { self.request = request }
        }
        let received = Received()
        let job = SupervisorJob(
            id: UUID(), kind: .backup, created: Date(), version: 1,
            state: .running, reference: nil, error: nil)
        let endpoint = SupervisorBackupCreateEndpoint { options in
            await received.record(options)
            return job
        }
        let body = Data(
            """
            {"name":"Manual","compressed":true,"background":true,
             "homeassistant":true,"folders":["ssl"],"addons":"ALL","location":[".local"]}
            """.utf8)
        let response = await endpoint.response(to: request(body))
        XCTAssertEqual(response.status, 200)
        let options = await received.request
        XCTAssertEqual(options?.includeAllAddons, true)
        XCTAssertEqual(options?.addons, [])
    }

    func testFullBackupRouteDefaultsToAllFoldersAndAcceptsEmptyBody() async throws {
        actor Capture {
            var last: SupervisorBackupRequest?
            func set(_ request: SupervisorBackupRequest) { last = request }
        }
        let capture = Capture()
        let endpoint = SupervisorBackupCreateEndpoint { options in
            await capture.set(options)
            return SupervisorJob(
                id: UUID(), kind: .backup, created: Date(), version: 1,
                state: .succeeded, reference: "abcd1234", error: nil)
        }
        let response = await endpoint.response(
            to: SupervisorHTTPRequest(
                method: "POST", target: "/backups/new/full", range: nil, body: Data()
            ))
        XCTAssertEqual(response.status, 200)
        let last = await capture.last
        let captured = try XCTUnwrap(last)
        XCTAssertEqual(captured.type, .full)
        XCTAssertTrue(captured.includeHomeAssistant)
        XCTAssertEqual(captured.folders, SupervisorBackupFolder.allCases)
        XCTAssertTrue(captured.compressed)
    }

    private func request(_ body: Data) -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: "POST", target: "/backups/new/partial", range: nil, body: body)
    }
}
