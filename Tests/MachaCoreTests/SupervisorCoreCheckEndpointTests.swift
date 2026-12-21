import Foundation
import XCTest

@testable import MachaCore

final class SupervisorCoreCheckEndpointTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String] = []

        func append(_ message: String) {
            lock.lock()
            defer { lock.unlock() }
            messages.append(message)
        }

        func read() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return messages
        }
    }

    func testForwardsCheckAndReturnsValidationErrors() async throws {
        for (result, errors, expected, expectedMessage) in [
            ("valid", "ignored", 200, nil as String?),
            (
                "invalid", "Integration error: foo - Integration 'foo' not found.", 400,
                "Integration error: foo - Integration 'foo' not found."
            ),
            ("invalid", "", 400, "Home Assistant configuration is invalid"),
        ] {
            let log = Log()
            let endpoint = SupervisorCoreCheckEndpoint(
                check: { request in
                    XCTAssertEqual(request.method, "POST")
                    XCTAssertEqual(request.target, "/api/config/core/check_config")
                    let payload = try! JSONSerialization.data(withJSONObject: ["result": result, "errors": errors])
                    return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: payload)
                }, report: { log.append($0) })
            let response = await endpoint.response(
                to: .init(
                    method: "POST", target: "/core/check",
                    range: nil, body: Data()))
            XCTAssertEqual(response.status, expected)
            guard case .data(let body) = response.body else { return XCTFail("Expected a response body") }
            if let expectedMessage {
                let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(json["message"] as? String, expectedMessage)
            }
            XCTAssertEqual(
                log.read(),
                [
                    "Core configuration check requested.",
                    result == "valid"
                        ? "Core configuration check completed."
                        : "Core configuration check failed.",
                ])
        }
    }

    func testAcceptsLegacyHomeAssistantCheckAlias() async {
        let endpoint = SupervisorCoreCheckEndpoint(
            check: { _ in
                SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"result":"valid","errors":null}"#.utf8))
            }, report: { _ in })
        let response = await endpoint.response(
            to: .init(
                method: "POST", target: "/homeassistant/check",
                range: nil, body: Data()))
        XCTAssertEqual(response.status, 200)
    }

    func testRejectsUnexpectedRequestsAndMalformedCoreResponses() async {
        let endpoint = SupervisorCoreCheckEndpoint(
            check: { _ in
                SupervisorHTTPResponse(status: 200, contentType: "application/json", body: Data("{}".utf8))
            }, report: { _ in })
        let invalid = await endpoint.response(
            to: .init(
                method: "POST", target: "/core/check",
                range: nil, body: Data(#"{"extra":true}"#.utf8)))
        XCTAssertEqual(invalid.status, 400)
        let result = await endpoint.response(
            to: .init(
                method: "POST", target: "/core/check",
                range: nil, body: Data()))
        XCTAssertEqual(result.status, 502)
    }
}
