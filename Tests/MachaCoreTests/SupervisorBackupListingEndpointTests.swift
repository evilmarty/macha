import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorBackupListingEndpointTests: XCTestCase {
    func testListsAndDescribesActualBackupLocations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SupervisorBackupStorage(directory: directory)
        try await publish(storage: storage, location: .local, protected: false)
        try await publish(storage: storage, location: .cloud, protected: true)
        let endpoint = SupervisorBackupListingEndpoint(storage: storage)
        let listing = await endpoint.response(to: request("/backups"))
        XCTAssertEqual(listing.status, 200)
        let list = try XCTUnwrap(try object(listing)["data"] as? [String: Any])
        let backups = try XCTUnwrap(list["backups"] as? [[String: Any]])
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(backups[0]["slug"] as? String, "abcd1234")
        XCTAssertEqual(backups[0]["protected"] as? Bool, false)
        XCTAssertEqual(backups[0]["size_bytes"] as? Int, 7)
        XCTAssertEqual(backups[0]["size"] as? Double, 0.0)
        XCTAssertTrue(backups[0]["location"] is NSNull)
        let listedLocations = try XCTUnwrap(backups[0]["locations"] as? [Any])
        XCTAssertEqual(listedLocations.count, 2)
        XCTAssertTrue(listedLocations[0] is NSNull)
        XCTAssertEqual(listedLocations[1] as? String, ".cloud_backup")
        let locations = try XCTUnwrap(backups[0]["location_attributes"] as? [String: [String: Any]])
        XCTAssertEqual(locations[".local"]?["protected"] as? Bool, false)
        XCTAssertEqual(locations[".cloud_backup"]?["protected"] as? Bool, true)
        XCTAssertEqual(locations[".cloud_backup"]?["size_bytes"] as? Int, 7)
        let content = try XCTUnwrap(backups[0]["content"] as? [String: Any])
        XCTAssertEqual(content["folders"] as? [String], ["ssl"])

        let response = await endpoint.response(to: request("/backups/abcd1234/info"))
        XCTAssertEqual(response.status, 200)
        let detail = try XCTUnwrap(try object(response)["data"] as? [String: Any])
        XCTAssertEqual(detail["protected"] as? Bool, false)
        XCTAssertEqual(detail["size_bytes"] as? Int, 7)
        XCTAssertEqual(detail["size"] as? Double, 0.0)
        XCTAssertTrue(detail["location"] is NSNull)
        let detailLocations = try XCTUnwrap(detail["locations"] as? [Any])
        XCTAssertEqual(detailLocations.count, 2)
        XCTAssertTrue(detailLocations[0] is NSNull)
        XCTAssertEqual(detailLocations[1] as? String, ".cloud_backup")
        XCTAssertEqual(detail["homeassistant"] as? String, "2026.12.2")
        XCTAssertEqual(detail["homeassistant_exclude_database"] as? Bool, false)
        XCTAssertEqual((detail["extra"] as? [String: Bool])?["automatic"], true)
        let missing = await endpoint.response(to: request("/backups/01234567/info"))
        XCTAssertEqual(missing.status, 404)
        let invalid = await endpoint.response(to: request("/backups/abcd1234/info?location=.local"))
        XCTAssertEqual(invalid.status, 400)
    }

    func testCloudOnlyBackupExcludedFromListingButAccessibleViaInfo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SupervisorBackupStorage(directory: directory)
        let payload = Data(repeating: 0x41, count: 1_572_864) // 1.5 MiB
        try await publish(storage: storage, slug: "1111aaaa", location: .cloud, protected: true, payload: payload)
        let endpoint = SupervisorBackupListingEndpoint(storage: storage)

        let listing = await endpoint.response(to: request("/backups"))
        XCTAssertEqual(listing.status, 200)
        let list = try XCTUnwrap(try object(listing)["data"] as? [String: Any])
        let backups = try XCTUnwrap(list["backups"] as? [[String: Any]])
        XCTAssertTrue(backups.isEmpty)

        let info = await endpoint.response(to: request("/backups/1111aaaa/info"))
        XCTAssertEqual(info.status, 200)
        let detail = try XCTUnwrap(try object(info)["data"] as? [String: Any])
        XCTAssertEqual(detail["protected"] as? Bool, true)
        XCTAssertEqual(detail["size_bytes"] as? Int, 1_572_864)
        XCTAssertEqual(detail["size"] as? Double, 1.5)
        XCTAssertEqual(detail["location"] as? String, ".cloud_backup")
        XCTAssertEqual(detail["locations"] as? [String], [".cloud_backup"])
    }

    func testConflictingLocationDoesNotAffectExistingListing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SupervisorBackupStorage(directory: directory)
        try await publish(storage: storage, location: .local, protected: false)
        do {
            try await publish(storage: storage, location: .cloud, protected: true, name: "different")
            XCTFail("Published conflicting metadata")
        } catch SupervisorBackupStorageError.invalidArchive {}
        let response = await SupervisorBackupListingEndpoint(storage: storage).response(to: request("/backups"))
        XCTAssertEqual(response.status, 200)
    }

    private func publish(storage: SupervisorBackupStorage, slug: String = "abcd1234",
                         location: SupervisorBackupLocation, protected: Bool,
                         name: String = "fixture", payload: Data = Data("fixture".utf8)) async throws {
        let job = UUID()
        let workspace = try await storage.createWorkspace(job: job, slug: slug, location: location)
        let output = workspace.appendingPathComponent("output")
        let archive = output.appendingPathComponent("archive.tar")
        try payload.write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        let document = Data("""
        {"slug":"\(slug)","name":"\(name)","date":"2026-01-01T00:00:00+00:00",
         "type":"partial","compressed":true,"protected":\(protected),"folders":["ssl"],
         "homeassistant":{"version":"2026.12.2","exclude_database":false},"extra":{"automatic":true}}
        """.utf8)
        let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document)
        let maxBytes = UInt64(max(1000, payload.count + 1000))
        let seal = try SupervisorRestorePipeline.seal(output, maximumBytes: maxBytes)
        let inspection = SupervisorBackupMetadataInspector.Result(metadata: metadata, document: document, seal: seal)
        try await storage.publishInspected(job: job, provisional: slug, location: location,
                                           inspection: inspection, maxArchiveBytes: maxBytes)
    }

    private func request(_ target: String) -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: "GET", target: target, range: nil, body: Data())
    }

    private func object(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let data) = response.body else { throw CocoaError(.fileReadCorruptFile) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
