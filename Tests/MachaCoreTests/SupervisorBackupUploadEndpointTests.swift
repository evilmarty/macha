import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorBackupUploadEndpointTests: XCTestCase {
    func testPassesSealedUploadAndFilenameToImport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let upload = try SupervisorUploadDirectory(directory: directory).create()
        try upload.write(Data("fixture".utf8))
        try upload.seal()
        let endpoint = SupervisorBackupUploadEndpoint { file, locations, filename in
            XCTAssertEqual(locations, [.local])
            XCTAssertEqual(filename, "fixture.tar")
            let reader = try file.openForReading()
            defer { try? reader.close() }
            XCTAssertEqual(try reader.readToEnd(), Data("fixture".utf8))
            return "abcd1234"
        }
        let response = await endpoint.response(to: request(
            "/backups/new/upload?location=.local&filename=fixture.tar", upload: upload
        ))
        XCTAssertEqual(response.status, 200)
        guard case .data(let data) = response.body else { return XCTFail("Expected JSON response") }
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((object["data"] as? [String: String])?["slug"], "abcd1234")
    }

    func testAcceptsMultipleLocationsAndEmptyLocalLocation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let upload = try SupervisorUploadDirectory(directory: directory).create()
        try upload.write(Data("fixture".utf8))
        try upload.seal()

        actor Recorder {
            var calls: [[SupervisorBackupLocation]] = []
            func append(_ locations: [SupervisorBackupLocation]) { calls.append(locations) }
        }
        let recorder = Recorder()
        let endpoint = SupervisorBackupUploadEndpoint { _, locations, _ in
            await recorder.append(locations)
            return "abcd1234"
        }

        let emptyLocal = await endpoint.response(to: request("/backups/new/upload?location=", upload: upload))
        XCTAssertEqual(emptyLocal.status, 200)

        let multi = await endpoint.response(to: request(
            "/backups/new/upload?location=.local&location=.cloud_backup", upload: upload
        ))
        XCTAssertEqual(multi.status, 200)

        let deduped = await endpoint.response(to: request(
            "/backups/new/upload?location=&location=.local&location=.cloud_backup", upload: upload
        ))
        XCTAssertEqual(deduped.status, 200)

        let calls = await recorder.calls
        XCTAssertEqual(calls, [[.local], [.local, .cloud], [.local, .cloud]])
    }

    func testRejectsUnsupportedLocationAndUnsafeFilename() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let upload = try SupervisorUploadDirectory(directory: directory).create()
        try upload.write(Data("fixture".utf8))
        try upload.seal()
        let endpoint = SupervisorBackupUploadEndpoint { _, _, _ in
            XCTFail("Invalid request reached importer")
            return "abcd1234"
        }
        for path in ["/backups/new/upload?location=unsupported",
                     "/backups/new/upload?location=.local&location=unsupported",
                     "/backups/new/upload?filename=..%2Fsecret.tar",
                     "/backups/new/upload?filename=foo%5Cbar.tar",
                     "/backups/new/upload?filename=fixture.zip",
                     "/backups/new/upload?filename=.tar",
                     "/backups/new/upload?filename=bad%0Aname.tar",
                     "/backups/new/upload?filename=bad%7Fname.tar"] {
            let response = await endpoint.response(to: request(path, upload: upload))
            XCTAssertEqual(response.status, 400, "Expected 400 for \(path)")
        }
    }

    private func request(_ target: String, upload: SupervisorUploadFile) -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: "POST", target: target, range: nil, body: Data(), upload: upload)
    }
}
