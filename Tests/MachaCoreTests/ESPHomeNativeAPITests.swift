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
        subWriter.writeUInt32(field: 1, value: 1)  // raw advertisements flag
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
            address: 0xAABB_CCDD_EEFF,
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
        XCTAssertEqual(address, 0xAABB_CCDD_EEFF)
        XCTAssertEqual(rssi, -73)
        XCTAssertEqual(addressType, 1)
        XCTAssertEqual(payload, ad.data)
    }

    func testGATTUUIDEncodingAndMessageRoundTrips() throws {
        // 16-bit Battery Service UUID 0x180F -> 0000180F-0000-1000-8000-00805F9B34FB
        let uuid16 = ESPHomeBluetoothUUID.encode128Bit(Data([0x18, 0x0F]))
        XCTAssertEqual(uuid16.0, 0x0000_180F_0000_1000)
        XCTAssertEqual(uuid16.1, 0x8000_0080_5F9B_34FB)

        // 128-bit UUID
        let raw128 = Data([
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10,
        ])
        let uuid128 = ESPHomeBluetoothUUID.encode128Bit(raw128)
        XCTAssertEqual(uuid128.0, 0x0102_0304_0506_0708)
        XCTAssertEqual(uuid128.1, 0x090A_0B0C_0D0E_0F10)

        let identity = ESPHomeProxyIdentity(macAddress: "02:11:22:33:44:55")
        XCTAssertEqual(ESPHomeProxyIdentity.esphomeVersion, "2026.5.1")
        XCTAssertTrue(identity.featureFlags.contains(.activeConnections))
        var session = ESPHomeSessionStateMachine(identity: identity)

        // Subscribe connections free
        let freeActions = try session.handle(
            ESPHomeFrame(
                messageType: ESPHomeMessageType.subscribeBluetoothConnectionsFreeRequest.rawValue,
                payload: Data()
            ),
            scannerState: .running,
            scannerMode: .passive
        )
        XCTAssertTrue(session.isSubscribedToConnectionsFree)
        XCTAssertEqual(freeActions, [.subscribeConnectionsFree])

        // Device connect v3 request
        var connectReq = ProtoWriter()
        connectReq.writeUInt64(field: 1, value: 0xAABB_CCDD_EEFF)
        connectReq.writeUInt32(field: 2, value: ESPHomeBluetoothDeviceRequestType.connectV3WithoutCache.rawValue)
        let connectActions = try session.handle(
            ESPHomeFrame(messageType: ESPHomeMessageType.bluetoothDeviceRequest.rawValue, payload: connectReq.data),
            scannerState: .running,
            scannerMode: .passive
        )
        XCTAssertEqual(connectActions, [.deviceRequest(address: 0xAABB_CCDD_EEFF, type: .connectV3WithoutCache)])

        // Scanner set mode request
        var modeReq = ProtoWriter()
        modeReq.writeUInt32(field: 1, value: ESPHomeBluetoothScannerMode.active.rawValue)
        let modeActions = try session.handle(
            ESPHomeFrame(
                messageType: ESPHomeMessageType.bluetoothScannerSetModeRequest.rawValue, payload: modeReq.data),
            scannerState: .running,
            scannerMode: .passive
        )
        XCTAssertEqual(modeActions, [.scannerSetMode(.active)])

        // GATT services response encoding
        let service = ESPHomeBluetoothGATTService(
            uuid: uuid16,
            handle: 1,
            characteristics: [
                ESPHomeBluetoothGATTCharacteristic(
                    uuid: ESPHomeBluetoothUUID.encode128Bit(Data([0x2A, 0x19])),
                    handle: 2,
                    properties: 0x12,
                    descriptors: [
                        ESPHomeBluetoothGATTDescriptor(
                            uuid: ESPHomeBluetoothUUID.encode128Bit(Data([0x29, 0x02])),
                            handle: 3
                        )
                    ]
                )
            ]
        )
        let servicesFrame = ESPHomeSessionStateMachine.encodeGATTGetServicesResponse(
            address: 0xAABB_CCDD_EEFF,
            services: [service]
        )
        XCTAssertEqual(servicesFrame.messageType, ESPHomeMessageType.bluetoothGATTGetServicesResponse.rawValue)
        XCTAssertFalse(servicesFrame.payload.isEmpty)
    }
}
