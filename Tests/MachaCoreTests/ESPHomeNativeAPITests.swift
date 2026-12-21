import Foundation
import XCTest
@testable import MachaCore

final class ESPHomeNativeAPITests: XCTestCase {
    func testFrameEncoderAndChunkedDecoder() throws {
        let frame1 = ESPHomeFrame(messageType: 1, payload: Data([0x0A, 0x04, 0x74, 0x65, 0x73, 0x74]))
        let frame2 = ESPHomeFrame(messageType: 93, payload: Data(repeating: 0xAB, count: 140))

        var wire = frame1.encodePlaintext()
        wire.append(frame2.encodePlaintext())

        var decoder = ESPHomeFrameDecoder()
        var decoded: [ESPHomeFrame] = []
        // Feed 3 bytes at a time to exercise partial varint and payload handling.
        var offset = 0
        while offset < wire.count {
            let end = min(offset + 3, wire.count)
            decoder.append(wire[offset..<end])
            while let frame = try decoder.nextFrame() {
                decoded.append(frame)
            }
            offset = end
        }

        XCTAssertEqual(decoded, [frame1, frame2])
    }

    func testInvalidPreambleThrows() {
        var decoder = ESPHomeFrameDecoder()
        decoder.append(Data([0x01, 0x00, 0x01]))
        XCTAssertThrowsError(try decoder.nextFrame()) { error in
            XCTAssertEqual(error as? ESPHomeProtoError, .invalidPreamble(0x01))
        }
    }

    func testSessionHandshakeAndDeviceInfo() throws {
        let identity = ESPHomeProxyIdentity(
            name: "macha-bt",
            friendlyName: "macHA BT",
            macAddress: "02:AA:BB:CC:DD:EE",
            featureFlags: [.passiveScan, .rawAdvertisements, .stateAndMode]
        )
        var session = ESPHomeSessionStateMachine(identity: identity)

        var helloWriter = ProtoWriter()
        helloWriter.writeString(field: 1, value: "Home Assistant 2026.1")
        helloWriter.writeUInt32(field: 2, value: 1)
        helloWriter.writeUInt32(field: 3, value: 10)
        let helloActions = try session.handle(
            ESPHomeFrame(messageType: ESPHomeMessageType.helloRequest.rawValue, payload: helloWriter.data),
            scannerState: .idle,
            scannerMode: .passive
        )
        XCTAssertTrue(session.hasSaidHello)
        XCTAssertEqual(session.clientInfo, "Home Assistant 2026.1")
        XCTAssertEqual(helloActions.count, 1)
        if case .send(let frame) = helloActions[0] {
            XCTAssertEqual(frame.messageType, ESPHomeMessageType.helloResponse.rawValue)
            var reader = ProtoReader(frame.payload)
            var major: UInt64 = 0
            var minor: UInt64 = 0
            var name = ""
            while let (field, wire) = try reader.readTag() {
                switch (field, wire) {
                case (1, 0): major = try reader.readVarint()
                case (2, 0): minor = try reader.readVarint()
                case (4, 2): name = try reader.readString()
                default: try reader.skipField(wireType: wire)
                }
            }
            XCTAssertEqual(major, 1)
            XCTAssertEqual(minor, 10)
            XCTAssertEqual(name, "macha-bt")
        } else {
            XCTFail("Expected HelloResponse send action")
        }

        let infoActions = try session.handle(
            ESPHomeFrame(messageType: ESPHomeMessageType.deviceInfoRequest.rawValue, payload: Data()),
            scannerState: .idle,
            scannerMode: .passive
        )
        if case .send(let frame) = infoActions.first {
            XCTAssertEqual(frame.messageType, ESPHomeMessageType.deviceInfoResponse.rawValue)
            var reader = ProtoReader(frame.payload)
            var mac = ""
            var btMac = ""
            var flags: UInt64 = 0
            while let (field, wire) = try reader.readTag() {
                switch (field, wire) {
                case (3, 2): mac = try reader.readString()
                case (15, 0): flags = try reader.readVarint()
                case (18, 2): btMac = try reader.readString()
                default: try reader.skipField(wireType: wire)
                }
            }
            XCTAssertEqual(mac, "02:AA:BB:CC:DD:EE")
            XCTAssertEqual(btMac, "02:AA:BB:CC:DD:EE")
            XCTAssertEqual(UInt32(flags), identity.featureFlags.rawValue)
        } else {
            XCTFail("Expected DeviceInfoResponse send action")
        }
    }

    func testSubscribeUnsubscribeAndRawAdvertisementEncoding() throws {
        let identity = ESPHomeProxyIdentity(macAddress: "02:11:22:33:44:55")
        var session = ESPHomeSessionStateMachine(identity: identity)

        var subWriter = ProtoWriter()
        subWriter.writeUInt32(field: 1, value: 1) // raw advertisements flag
        let subActions = try session.handle(
            ESPHomeFrame(
                messageType: ESPHomeMessageType.subscribeBluetoothLEAdvertisementsRequest.rawValue,
                payload: subWriter.data
            ),
            scannerState: .running,
            scannerMode: .passive
        )
        XCTAssertTrue(session.isSubscribedToAdvertisements)
        XCTAssertEqual(subActions.count, 2)
        XCTAssertEqual(subActions[0], .subscribed(raw: true))
        if case .send(let stateFrame) = subActions[1] {
            XCTAssertEqual(stateFrame.messageType, ESPHomeMessageType.bluetoothScannerStateResponse.rawValue)
        } else {
            XCTFail("Expected BluetoothScannerStateResponse")
        }

        let unsubActions = try session.handle(
            ESPHomeFrame(
                messageType: ESPHomeMessageType.unsubscribeBluetoothLEAdvertisementsRequest.rawValue,
                payload: Data()
            ),
            scannerState: .running,
            scannerMode: .passive
        )
        XCTAssertFalse(session.isSubscribedToAdvertisements)
        XCTAssertEqual(unsubActions, [.unsubscribed])

        let ad = BLEAdvertisement(
            address: 0xAABBCCDDEEFF,
            addressType: 1,
            rssi: -73,
            data: Data([0x02, 0x01, 0x06, 0x03, 0x03, 0xD2, 0xFC])
        )
        let rawFrame = ESPHomeSessionStateMachine.encodeRawAdvertisementsResponse([ad])
        XCTAssertEqual(rawFrame.messageType, ESPHomeMessageType.bluetoothLERawAdvertisementsResponse.rawValue)

        var outerReader = ProtoReader(rawFrame.payload)
        let tag = try outerReader.readTag()
        XCTAssertEqual(tag?.field, 1)
        XCTAssertEqual(tag?.wireType, 2)
        let entryData = try outerReader.readBytes()

        var entryReader = ProtoReader(entryData)
        var address: UInt64 = 0
        var rssi: Int32 = 0
        var addressType: UInt64 = 0
        var payload = Data()
        while let (field, wire) = try entryReader.readTag() {
            switch (field, wire) {
            case (1, 0): address = try entryReader.readVarint()
            case (2, 0): rssi = ProtoReader.decodeZigZag32(UInt32(truncatingIfNeeded: try entryReader.readVarint()))
            case (3, 0): addressType = try entryReader.readVarint()
            case (4, 2): payload = try entryReader.readBytes()
            default: try entryReader.skipField(wireType: wire)
            }
        }
        XCTAssertEqual(address, 0xAABBCCDDEEFF)
        XCTAssertEqual(rssi, -73)
        XCTAssertEqual(addressType, 1)
        XCTAssertEqual(payload, ad.data)
    }
}
