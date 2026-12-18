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

    func testForwardsCheckAndRejectsInvalidConfigurationWithoutLeakingDetails() async throws {
        for (result, expected) in [("valid", 200), ("invalid", 400)] {
            let log = Log()
            let endpoint = SupervisorCoreCheckEndpoint(check: { request in
                XCTAssertEqual(request.method, "POST")
                XCTAssertEqual(request.target, "/api/config/core/check_config")
                return SupervisorHTTPResponse(status: 200, contentType: "application/json",
                                              body: Data(#"{"result":"\#(result)","errors":"private detail"}"#.utf8))
            }, report: { log.append($0) })
            let response = await endpoint.response(to: .init(method: "POST", target: "/core/check",
                                                             range: nil, body: Data()))
            XCTAssertEqual(response.status, expected)
            guard case .data(let body) = response.body else { return XCTFail("Expected a response body") }
            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("private detail"))
            XCTAssertEqual(log.read(), ["Core configuration check requested.",
                                       result == "valid" ? "Core configuration check completed."
                                                         : "Core configuration check failed."])
        }
    }

    func testRejectsUnexpectedRequestsAndMalformedCoreResponses() async {
        let endpoint = SupervisorCoreCheckEndpoint(check: { _ in
            SupervisorHTTPResponse(status: 200, contentType: "application/json", body: Data("{}".utf8))
        }, report: { _ in })
        let invalid = await endpoint.response(to: .init(method: "POST", target: "/core/check",
                                                        range: nil, body: Data(#"{"extra":true}"#.utf8)))
        XCTAssertEqual(invalid.status, 400)
        let result = await endpoint.response(to: .init(method: "POST", target: "/core/check",
                                                       range: nil, body: Data()))
        XCTAssertEqual(result.status, 502)
    }
}
