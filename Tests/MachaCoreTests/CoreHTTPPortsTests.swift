import XCTest

@testable import MachaCore

private actor SwitchingPorts {
    private var oldPortChecks = 0

    func isReady(_ port: UInt16) -> Bool {
        guard port == 8123 else { return true }
        oldPortChecks += 1
        return oldPortChecks == 1
    }
}

final class CoreHTTPPortsTests: XCTestCase {
    func testReadsStableAndPendingPortsIncludingRecoveryFallback() throws {
        let data = Data(
            #"{"version":3,"data":{"stable":{"server_port":8123},"pending":{"server_port":18924,"error":null}}}"#.utf8)
        XCTAssertEqual(try CoreHTTPPorts.candidates(from: data), [8123, 18924])

        let custom = Data(#"{"version":3,"data":{"stable":{"server_port":18925},"pending":null}}"#.utf8)
        XCTAssertEqual(try CoreHTTPPorts.candidates(from: custom), [18925, 8123])
    }

    func testIgnoresFailedPendingPortAndRejectsMalformedConfiguration() throws {
        let failed = Data(
            #"{"version":3,"data":{"stable":{"server_port":8123},"pending":{"server_port":18924,"error":"apply_failed"}}}"#
                .utf8)
        XCTAssertEqual(try CoreHTTPPorts.candidates(from: failed), [8123])
        for data in [
            Data(#"{"version":3,"data":{"stable":{"server_port":0}}}"#.utf8),
            Data(#"{"version":3,"data":{"stable":{}}}"#.utf8),
            Data(#"{"version":99,"data":{"stable":{"server_port":8123}}}"#.utf8),
            Data("not json".utf8),
        ] {
            XCTAssertThrowsError(try CoreHTTPPorts.candidates(from: data))
        }
    }

    func testReadsLegacyStoredPorts() throws {
        let versionOne = Data(#"{"version":1,"data":{"server_port":18924}}"#.utf8)
        let versionTwo = Data(
            #"{"version":2,"data":{"stable":{"server_port":8123},"pending":{"server_port":18924}}}"#.utf8)
        XCTAssertEqual(try CoreHTTPPorts.candidates(from: versionOne), [18924, 8123])
        XCTAssertEqual(try CoreHTTPPorts.candidates(from: versionTwo), [8123, 18924])
    }

    func testSelectsTheRespondingPortAndRejectsAmbiguousResults() async throws {
        let candidates: [UInt16] = [8123, 18924]
        let current = try await CoreHTTPPorts.activePort(in: candidates) { $0 == 8123 }
        XCTAssertEqual(current, 8123)
        let changed = try await CoreHTTPPorts.activePort(in: candidates) { $0 == 18924 }
        XCTAssertEqual(changed, 18924)
        let unavailable = try await CoreHTTPPorts.activePort(in: candidates) { _ in false }
        XCTAssertNil(unavailable)
        do {
            _ = try await CoreHTTPPorts.activePort(in: candidates) { _ in true }
            XCTFail("Multiple responding ports must not be guessed")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("multiple"))
        }
    }

    func testRechecksPortsWhenCoreSwitchesDuringDiscovery() async throws {
        let switching = SwitchingPorts()
        let port = try await CoreHTTPPorts.activePort(in: [8123, 18924]) {
            await switching.isReady($0)
        }
        XCTAssertEqual(port, 18924)
    }
}
