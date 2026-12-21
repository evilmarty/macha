import Darwin
import Foundation
import XCTest

@testable import MachaCore

final class MDNSRelayTests: XCTestCase {
    func testUnicastQuestionsBecomeMulticastIncludingCompressedNames() throws {
        let query = Data([
            0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0,
            3, 102, 111, 111, 5, 108, 111, 99, 97, 108, 0, 0, 12, 0x80, 1,
            0xc0, 12, 0, 1, 0x80, 1,
        ])
        var expected = query
        expected[25] = 0
        expected[31] = 0
        XCTAssertEqual(multicastMDNSQuestions(query), expected)
    }

    func testRejectsMalformedQuestionsAndResponses() {
        for packet in [
            Data(),
            Data([0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xc0]),
            Data([0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xc0, 0xff, 0, 1, 0, 1]),
            Data([0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        ] {
            XCTAssertNil(multicastMDNSQuestions(packet))
        }
    }

    func testRoutingDoesNotBridgeLANsOrForwardUnrelatedGuestTraffic() {
        let lan: Set<UInt32> = [2, 3]
        func route(
            _ index: UInt32, _ guest: Bool, _ response: Bool,
            port: UInt16 = 5353, multicast: Bool = true
        ) -> MDNSDirection {
            mdnsDirection(
                index: index, gateway: 1, lan: lan, senderIsGuest: guest,
                senderPort: port, multicastDestination: multicast, response: response)
        }
        XCTAssertEqual(route(1, true, false), .guestQuery)
        XCTAssertEqual(route(2, false, true), .lanResponse)
        XCTAssertEqual(route(3, false, true), .lanResponse)
        XCTAssertEqual(route(1, false, false), .ignore)
        XCTAssertEqual(route(1, true, true), .ignore)
        XCTAssertEqual(route(2, false, false), .ignore)
        XCTAssertEqual(route(4, false, true), .ignore)
        XCTAssertEqual(route(2, false, true, port: 9999), .ignore)
        XCTAssertEqual(route(2, false, true, multicast: false), .ignore)
    }

    func testIPv6LANResponsesRequireTheExpectedInterfacePortAndDestination() {
        let lan: Set<UInt32> = [2, 3]
        func accepts(
            _ index: UInt32, port: UInt16 = 5353,
            multicast: Bool = true, response: Bool = true
        ) -> Bool {
            mdnsIPv6LANResponse(
                index: index, lan: lan, senderPort: port,
                multicastDestination: multicast, response: response)
        }
        XCTAssertTrue(accepts(2))
        XCTAssertTrue(accepts(3))
        XCTAssertFalse(accepts(1))
        XCTAssertFalse(accepts(2, port: 9999))
        XCTAssertFalse(accepts(2, multicast: false))
        XCTAssertFalse(accepts(2, response: false))
    }

    func testIPv6InterfacesRequireAnActiveMulticastLANAddress() {
        let flags = Int32(IFF_UP | IFF_RUNNING | IFF_MULTICAST)
        var linkLocal = in6_addr()
        var multicast = in6_addr()
        XCTAssertEqual(inet_pton(AF_INET6, "fe80::1", &linkLocal), 1)
        XCTAssertEqual(inet_pton(AF_INET6, "ff02::fb", &multicast), 1)
        XCTAssertTrue(mdnsIPv6LANEligible(name: "en1", flags: flags, address: linkLocal))
        XCTAssertFalse(mdnsIPv6LANEligible(name: "bridge100", flags: flags, address: linkLocal))
        XCTAssertFalse(mdnsIPv6LANEligible(name: "en1", flags: flags & ~IFF_RUNNING, address: linkLocal))
        XCTAssertFalse(mdnsIPv6LANEligible(name: "en1", flags: flags & ~IFF_MULTICAST, address: linkLocal))
        XCTAssertFalse(mdnsIPv6LANEligible(name: "en1", flags: flags | IFF_POINTOPOINT, address: linkLocal))
        XCTAssertFalse(mdnsIPv6LANEligible(name: "en1", flags: flags, address: in6_addr()))
        XCTAssertFalse(mdnsIPv6LANEligible(name: "en1", flags: flags, address: multicast))
    }

    func testLoopGuardSuppressesOnlyRecentEchoesOnTheEgressInterface() {
        var guarder = MDNSLoopGuard()
        let packet = Data([1, 2, 3])
        guarder.record(packet, index: 2, now: 10)
        XCTAssertTrue(guarder.isEcho(packet, index: 2, now: 11))
        XCTAssertFalse(guarder.isEcho(packet, index: 3, now: 11))
        XCTAssertFalse(guarder.isEcho(Data([1, 2, 4]), index: 2, now: 11))
        XCTAssertFalse(guarder.isEcho(packet, index: 2, now: 12))
    }

    func testInvalidNetworkAddressesAreReported() {
        XCTAssertThrowsError(try MDNSRelay(gateway: "not-an-address", guest: "127.0.0.1", onFailure: { _ in }))
    }
}
