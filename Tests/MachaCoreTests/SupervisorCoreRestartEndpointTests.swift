import Foundation
import XCTest
@testable import MachaCore

final class SupervisorCoreRestartEndpointTests: XCTestCase {
    func testRestartValidatesRequestsAndReportsBusy() async {
        let endpoint = SupervisorCoreRestartEndpoint(restart: { throw SupervisorJobError.busy }, report: { _ in })
        let invalid = await endpoint.response(to: .init(method: "POST", target: "/core/restart",
                                                        range: nil, body: Data(#"{"extra":true}"#.utf8)))
        XCTAssertEqual(invalid.status, 400)
        let method = await endpoint.response(to: .init(method: "GET", target: "/core/restart",
                                                       range: nil, body: Data()))
        XCTAssertEqual(method.status, 405)
        let busy = await endpoint.response(to: .init(method: "POST", target: "/core/restart",
                                                     range: nil, body: Data()))
        XCTAssertEqual(busy.status, 409)
    }

    func testRestartReturnsSuccessAndDoesNotExposeFailureDetails() async {
        let success = SupervisorCoreRestartEndpoint(restart: {}, report: { _ in })
        let request = SupervisorHTTPRequest(method: "POST", target: "/core/restart",
                                            range: nil, body: Data("{}".utf8))
        let result = await success.response(to: request)
        XCTAssertEqual(result.status, 200)
        guard case .data(let body) = result.body else { return XCTFail("Expected a response body") }
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"result":"ok","data":{}}"#)
        let failure = SupervisorCoreRestartEndpoint(restart: {
            throw RuntimeError.startup("private details")
        }, report: { _ in })
        let failed = await failure.response(to: request)
        XCTAssertEqual(failed.status, 500)
        guard case .data(let failureBody) = failed.body else { return XCTFail("Expected a response body") }
        XCTAssertFalse(String(decoding: failureBody, as: UTF8.self).contains("private details"))
    }
}
