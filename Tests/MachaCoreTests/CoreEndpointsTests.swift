import XCTest

@testable import MachaCore

final class CoreEndpointsTests: XCTestCase {
    private let addresses = ["127.0.0.1", "192.0.2.10"]

    func testIncludesResolvedVMGatewayAndPrefersHostname() {
        let selected = CoreEndpoints.select(
            addresses: addresses, vmGateway: "192.0.2.1",
            port: 18924, localName: "starscream"
        ) { _ in
            ["127.0.0.1", "192.0.2.10", "192.0.2.1"]
        }
        XCTAssertEqual(selected.listenerAddresses, ["127.0.0.1", "192.0.2.10", "192.0.2.1"])
        XCTAssertEqual(
            selected.urls,
            [
                "http://starscream.local:18924",
                "http://127.0.0.1:18924",
                "http://192.0.2.10:18924",
            ])
    }

    func testDoesNotAddVMGatewayUnlessNeededForAUsableHostname() {
        let unresolved = CoreEndpoints.select(
            addresses: addresses, vmGateway: "192.0.2.1",
            port: 8123, localName: "starscream"
        ) { _ in
            ["192.0.2.10"]
        }
        XCTAssertEqual(unresolved.listenerAddresses, addresses)
        XCTAssertEqual(unresolved.urls.first, "http://starscream.local:8123")

        let unavailable = CoreEndpoints.select(
            addresses: addresses, vmGateway: nil,
            port: 8123, localName: "starscream"
        ) { _ in
            ["192.0.2.10", "192.0.2.1"]
        }
        XCTAssertEqual(unavailable.listenerAddresses, addresses)
        XCTAssertEqual(unavailable.urls.first, "http://127.0.0.1:8123")

        for gateway in [nil, "192.0.2.1"] {
            let unexpected = CoreEndpoints.select(
                addresses: addresses, vmGateway: gateway,
                port: 8123, localName: "starscream"
            ) { _ in
                ["192.0.2.10", "192.0.2.1", "192.0.2.99"]
            }
            XCTAssertEqual(unexpected.listenerAddresses, addresses)
            XCTAssertEqual(unexpected.urls.first, "http://127.0.0.1:8123")
        }
    }

    func testPrefersLocalHostnameAndKeepsNumericAlternatives() {
        let urls = CoreEndpoints.select(addresses: addresses, vmGateway: nil, port: 18924, localName: "starscream") {
            host in
            XCTAssertEqual(host, "starscream.local")
            return ["127.0.0.1", "192.0.2.10"]
        }.urls
        XCTAssertEqual(
            urls,
            [
                "http://starscream.local:18924",
                "http://127.0.0.1:18924",
                "http://192.0.2.10:18924",
            ])
    }

    func testFallsBackWhenNameIsMissingInvalidOrNotOnAListener() {
        let expected = ["http://127.0.0.1:8123", "http://192.0.2.10:8123"]
        for name in [nil, "", "-invalid", "other.local"] {
            let urls = CoreEndpoints.select(addresses: addresses, vmGateway: nil, port: 8123, localName: name) { _ in
                XCTFail("An unavailable or invalid name must not be resolved")
                return []
            }.urls
            XCTAssertEqual(urls, expected)
        }
        for resolved in [[], ["192.0.2.11"], ["127.0.0.1"], ["192.0.2.10", "192.0.2.11"]] {
            XCTAssertEqual(
                CoreEndpoints.select(addresses: addresses, vmGateway: nil, port: 8123, localName: "starscream") {
                    _ in resolved
                }.urls, expected)
        }
    }

    func testFallsBackWhenResolutionFails() {
        let urls = CoreEndpoints.select(addresses: addresses, vmGateway: nil, port: 8123, localName: "starscream") {
            _ in
            throw CocoaError(.fileReadUnknown)
        }.urls
        XCTAssertEqual(urls, ["http://127.0.0.1:8123", "http://192.0.2.10:8123"])
    }
}
