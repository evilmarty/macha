import ContainerizationExtras
import Darwin
import Foundation
import Virtualization
import XCTest

@testable import MachaCore

final class SupervisedCoreConfigurationTests: XCTestCase {
    func testIsolatedInterfaceUsesDisconnectedDatagramNetwork() throws {
        let address = try CIDRv4("192.0.2.2/24")
        let interface = try IsolatedGuestInterface(address: address)
        XCTAssertEqual(interface.ipv4Address, address)
        XCTAssertNil(interface.ipv4Gateway)
        let attachment = try XCTUnwrap(try interface.device().attachment as? VZFileHandleNetworkDeviceAttachment)
        let fd = attachment.fileHandle.fileDescriptor
        var peer = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getpeername(fd, $0, &length)
            }
        }
        XCTAssertEqual(result, 0)
        XCTAssertEqual(Int32(peer.ss_family), AF_UNIX)
        var type: Int32 = 0
        var typeLength = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &typeLength), 0)
        XCTAssertEqual(type, SOCK_DGRAM)
    }

    func testIsolatedInterfaceDrainsPackets() throws {
        let interface = try IsolatedGuestInterface(address: CIDRv4("192.0.2.2/24"))
        let attachment = try XCTUnwrap(try interface.device().attachment as? VZFileHandleNetworkDeviceAttachment)
        let fd = attachment.fileHandle.fileDescriptor
        let deadline = Date().addingTimeInterval(5)
        var packets = 0
        var packet = [UInt8](repeating: 0, count: 512)
        while packets < 256, Date() < deadline {
            let count = send(fd, &packet, packet.count, MSG_DONTWAIT)
            if count == packet.count {
                packets += 1
            } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS) {
                usleep(1_000)
            } else {
                XCTFail("Unable to send isolated packet: \(errno)")
                break
            }
        }
        XCTAssertEqual(packets, 256)
        withExtendedLifetime(interface) {}
    }
}
