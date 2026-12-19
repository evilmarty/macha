import Foundation
import XCTest
@testable import MachaCore

final class SupervisorCoreRestartEndpointTests: XCTestCase {
    private final class RecordedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Bool] = []

        func append(_ value: Bool) {
            lock.lock()
            defer { lock.unlock() }
            values.append(value)
        }

        func read() -> [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    func testRestartValidatesRequestsAndReportsBusy() async {
        let endpoint = SupervisorCoreRestartEndpoint(restart: { _ in throw SupervisorJobError.busy }, report: { _ in })
        let invalid = await endpoint.response(to: .init(method: "POST", target: "/core/restart",
                                                        range: nil, body: Data(#"{"extra":true}"#.utf8)))
        XCTAssertEqual(invalid.status, 400)
        let badSafeMode = await endpoint.response(to: .init(method: "POST", target: "/core/restart",
                                                            range: nil, body: Data(#"{"safe_mode":1}"#.utf8)))
        XCTAssertEqual(badSafeMode.status, 400)
        let badForce = await endpoint.response(to: .init(method: "POST", target: "/core/restart",
                                                         range: nil, body: Data(#"{"force":"yes"}"#.utf8)))
        XCTAssertEqual(badForce.status, 400)
        let method = await endpoint.response(to: .init(method: "GET", target: "/core/restart",
                                                       range: nil, body: Data()))
        XCTAssertEqual(method.status, 405)
        let busy = await endpoint.response(to: .init(method: "POST", target: "/core/restart",
                                                     range: nil, body: Data()))
        XCTAssertEqual(busy.status, 409)
    }

    func testRestartAcceptsSafeModeAndForceAndGuardsOfflineMigration() async {
        let recorded = RecordedFlag()
        let offlineMigrationState = SupervisorHTTPResponse(
            status: 200, contentType: "application/json",
            body: Data(#"{"state":"RUNNING","recorder_state":{"migration_in_progress":true,"migration_is_live":false}}"#.utf8)
        )
        let endpoint = SupervisorCoreRestartEndpoint(
            checkState: { request in
                XCTAssertEqual(request.method, "GET")
                XCTAssertEqual(request.target, "/api/core/state")
                return offlineMigrationState
            },
            restart: { safeMode in recorded.append(safeMode) },
            report: { _ in }
        )
        let blocked = await endpoint.response(to: .init(method: "POST", target: "/core/restart",
                                                        range: nil, body: Data(#"{"safe_mode":true}"#.utf8)))
        XCTAssertEqual(blocked.status, 400)
        XCTAssertEqual(recorded.read(), [])

        let forced = await endpoint.response(to: .init(method: "POST", target: "/homeassistant/restart",
                                                       range: nil, body: Data(#"{"safe_mode":true,"force":true}"#.utf8)))
        XCTAssertEqual(forced.status, 200)
        XCTAssertEqual(recorded.read(), [true])

        let liveMigration = SupervisorCoreRestartEndpoint(
            checkState: { _ in
                SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"state":"RUNNING","recorder_state":{"migration_in_progress":true,"migration_is_live":true}}"#.utf8)
                )
            },
            restart: { safeMode in recorded.append(safeMode) },
            report: { _ in }
        )
        let allowed = await liveMigration.response(to: .init(method: "POST", target: "/core/restart",
                                                             range: nil, body: Data(#"{"safe_mode":false}"#.utf8)))
        XCTAssertEqual(allowed.status, 200)
        XCTAssertEqual(recorded.read(), [true, false])
    }

    func testRestartReturnsSuccessAndDoesNotExposeFailureDetails() async {
        let success = SupervisorCoreRestartEndpoint(restart: { _ in }, report: { _ in })
        let request = SupervisorHTTPRequest(method: "POST", target: "/core/restart",
                                            range: nil, body: Data("{}".utf8))
        let result = await success.response(to: request)
        XCTAssertEqual(result.status, 200)
        guard case .data(let body) = result.body else { return XCTFail("Expected a response body") }
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"result":"ok","data":{}}"#)
        let failure = SupervisorCoreRestartEndpoint(restart: { _ in
            throw RuntimeError.startup("private details")
        }, report: { _ in })
        let failed = await failure.response(to: request)
        XCTAssertEqual(failed.status, 500)
        guard case .data(let failureBody) = failed.body else { return XCTFail("Expected a response body") }
        XCTAssertFalse(String(decoding: failureBody, as: UTF8.self).contains("private details"))
    }
}
