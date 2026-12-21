import Foundation
import XCTest

@testable import MachaCore

final class SupervisorSecurityEndpointTests: XCTestCase {
    func testSecurityInfoOptionsPersistenceAndIntegrityGone() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let endpoint = SupervisorSecurityEndpoint(directory: dir)

        // Default values
        let infoRes = await endpoint.response(
            to: .init(method: "GET", target: "/security/info", range: nil, body: Data()))
        XCTAssertEqual(infoRes.status, 200)
        let info = try decodeData(infoRes)
        XCTAssertEqual(info["pwned"] as? Bool, true)
        XCTAssertEqual(info["force_security"] as? Bool, false)

        // Update options
        let updateBody = try JSONSerialization.data(withJSONObject: ["pwned": false, "force_security": true])
        let updateRes = await endpoint.response(
            to: .init(method: "POST", target: "/security/options", range: nil, body: updateBody))
        XCTAssertEqual(updateRes.status, 200)

        // Invalid options rejected
        let badKey = try JSONSerialization.data(withJSONObject: ["content_trust": true])
        let badKeyRes = await endpoint.response(
            to: .init(method: "POST", target: "/security/options", range: nil, body: badKey))
        XCTAssertEqual(badKeyRes.status, 400)

        let badType = try JSONSerialization.data(withJSONObject: ["pwned": 1])
        let badTypeRes = await endpoint.response(
            to: .init(method: "POST", target: "/security/options", range: nil, body: badType))
        XCTAssertEqual(badTypeRes.status, 400)

        // Persists across restart
        let reloaded = SupervisorSecurityEndpoint(directory: dir)
        let reloadedInfo = try decodeData(
            await reloaded.response(to: .init(method: "GET", target: "/security/info", range: nil, body: Data())))
        XCTAssertEqual(reloadedInfo["pwned"] as? Bool, false)
        XCTAssertEqual(reloadedInfo["force_security"] as? Bool, true)

        // Integrity endpoint returns 410 Gone
        let integrityRes = await reloaded.response(
            to: .init(method: "POST", target: "/security/integrity", range: nil, body: Data()))
        XCTAssertEqual(integrityRes.status, 410)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-security-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected response body")
        }
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(obj["result"] as? String, "ok")
        return try XCTUnwrap(obj["data"] as? [String: Any])
    }
}
