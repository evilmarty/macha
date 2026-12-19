import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorJobEndpointTests: XCTestCase {
    func testStatusAndEventReportActualJobState() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let job = try await jobs.start(.backup)
        let endpoint = SupervisorJobEndpoint(jobs: jobs)
        let hex = job.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let request = SupervisorHTTPRequest(method: "GET", target: "/jobs/\(hex)", range: nil, body: Data())
        let running = await endpoint.response(to: request)
        XCTAssertEqual(running.status, 200)
        let runningObject = try object(running)
        let runningData = try XCTUnwrap(runningObject["data"] as? [String: Any])
        XCTAssertEqual(runningData["uuid"] as? String, hex)
        XCTAssertEqual(runningData["done"] as? Bool, false)
        XCTAssertTrue(runningData["reference"] is NSNull)
        let infoRequest = SupervisorHTTPRequest(method: "GET", target: "/jobs/info", range: nil, body: Data())
        let info = await endpoint.info(to: infoRequest)
        let infoData = try XCTUnwrap(try object(info)["data"] as? [String: Any])
        let active = try XCTUnwrap(infoData["jobs"] as? [[String: Any]])
        XCTAssertEqual(active.first?["uuid"] as? String, hex)

        let completed = try await jobs.succeed(job.id, reference: "abcd1234")
        let response = await endpoint.response(to: request)
        let data = try XCTUnwrap(try object(response)["data"] as? [String: Any])
        XCTAssertEqual(data["reference"] as? String, "abcd1234")
        XCTAssertEqual(data["done"] as? Bool, true)
        XCTAssertEqual((data["errors"] as? [Any])?.count, 0)
        let completedInfo = await endpoint.info(to: infoRequest)
        let completedInfoData = try XCTUnwrap(try object(completedInfo)["data"] as? [String: Any])
        XCTAssertTrue((completedInfoData["jobs"] as? [Any])?.isEmpty == true)
        let event = try XCTUnwrap(try JSONSerialization.jsonObject(with: SupervisorJobEndpoint.event(for: completed)) as? [String: Any])
        let outer = try XCTUnwrap(event["data"] as? [String: Any])
        XCTAssertEqual(outer["event"] as? String, "job")
        let eventData = try XCTUnwrap(outer["data"] as? [String: Any])
        XCTAssertEqual(eventData["uuid"] as? String, hex)
        XCTAssertEqual(eventData["reference"] as? String, "abcd1234")
    }

    func testRejectsMalformedIdentifiersAndUnknownJobs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: directory))
        for path in ["/jobs/../x", "/jobs/123456789012345678901234567890ab?x=1",
                     "/jobs/123456789012345678901234567890AB",
                     "/jobs/123456789012345678901234567890ab"] {
            let response = await endpoint.response(to: SupervisorHTTPRequest(
                method: "GET", target: path, range: nil, body: Data()
            ))
            XCTAssertEqual(response.status, 404)
        }
    }

    func testExposesAllJobKindsAndKeepsRestoreRunningUntilFinalized() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let endpoint = SupervisorJobEndpoint(jobs: jobs)
        let infoRequest = SupervisorHTTPRequest(method: "GET", target: "/jobs/info", range: nil, body: Data())
        for kind in [SupervisorJob.Kind.importBackup, .deleteBackup] {
            let job = try await jobs.start(kind)
            let runningInfo = await endpoint.info(to: infoRequest)
            let runningJobs = try XCTUnwrap((try object(runningInfo)["data"] as? [String: Any])?["jobs"] as? [[String: Any]])
            XCTAssertEqual(runningJobs.first?["uuid"] as? String, job.hexID)
            XCTAssertEqual(runningJobs.first?["done"] as? Bool, false)

            let lookupRequest = SupervisorHTTPRequest(method: "GET", target: "/jobs/\(job.hexID)", range: nil, body: Data())
            let runningLookup = await endpoint.response(to: lookupRequest)
            XCTAssertEqual(runningLookup.status, 200)
            let runningData = try XCTUnwrap(try object(runningLookup)["data"] as? [String: Any])
            XCTAssertEqual(runningData["uuid"] as? String, job.hexID)
            XCTAssertEqual(runningData["done"] as? Bool, false)

            _ = try await jobs.succeed(job.id, reference: "abcd1234")
            let completedLookup = await endpoint.response(to: lookupRequest)
            XCTAssertEqual(completedLookup.status, 200)
            let completedData = try XCTUnwrap(try object(completedLookup)["data"] as? [String: Any])
            XCTAssertEqual(completedData["done"] as? Bool, true)
            XCTAssertEqual(completedData["reference"] as? String, "abcd1234")
        }
        let restore = try await jobs.start(.restore)
        _ = try await jobs.succeedRestoreForFinalization(restore.id)
        let heldResponse = await endpoint.info(to: infoRequest)
        let held = try XCTUnwrap(try object(heldResponse)["data"] as? [String: Any])
        let visible = try XCTUnwrap((held["jobs"] as? [[String: Any]])?.first)
        XCTAssertEqual(visible["done"] as? Bool, false)
        XCTAssertEqual(visible["uuid"] as? String, restore.hexID)
        try await jobs.completeRestoreFinalization(restore.id)
        let finishedResponse = await endpoint.info(to: infoRequest)
        let finished = try XCTUnwrap(try object(finishedResponse)["data"] as? [String: Any])
        XCTAssertTrue((finished["jobs"] as? [Any])?.isEmpty == true)
    }

    private func object(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let data) = response.body else { throw CocoaError(.fileReadCorruptFile) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
