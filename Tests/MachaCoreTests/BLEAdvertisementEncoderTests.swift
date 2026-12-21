import Foundation
import XCTest

@testable import MachaCore

final class BLEAdvertisementEncoderTests: XCTestCase {
    func testEncodesBTHomeServiceDataAndManufacturerData() {
        // BTHome v2 service UUID 0xFCD2 (big-endian as CoreBluetooth CBUUID.data provides it)
        let encoded = BLEAdvertisementEncoder.encode(
            localName: "TempSensor",
            txPowerLevel: -8,
            isConnectable: true,
            serviceUUIDs: [Data([0xFC, 0xD2])],
            serviceData: [(uuid: Data([0xFC, 0xD2]), payload: Data([0x40, 0x02, 0xC4, 0x09]))],
            manufacturerData: Data([0x4C, 0x00, 0x10, 0x05])
        )

        XCTAssertLessThanOrEqual(encoded.count, BLEAdvertisementEncoder.maxRawAdvertisementLength)

        var structures: [(type: UInt8, payload: Data)] = []
        var offset = 0
        while offset < encoded.count {
            let length = Int(encoded[offset])
            XCTAssertGreaterThan(length, 0)
            XCTAssertLessThanOrEqual(offset + 1 + length, encoded.count)
            let type = encoded[offset + 1]
            let payload = Data(encoded[(offset + 2)..<(offset + 1 + length)])
            structures.append((type, payload))
            offset += 1 + length
        }

        // Flags (0x01)
        XCTAssertEqual(structures.first(where: { $0.type == 0x01 })?.payload, Data([0x06]))
        // Manufacturer Data (0xFF)
        XCTAssertEqual(structures.first(where: { $0.type == 0xFF })?.payload, Data([0x4C, 0x00, 0x10, 0x05]))
        // Service Data 16-bit (0x16) with little-endian UUID 0xD2, 0xFC
        XCTAssertEqual(
            structures.first(where: { $0.type == 0x16 })?.payload,
            Data([0xD2, 0xFC, 0x40, 0x02, 0xC4, 0x09])
        )
        // Complete 16-bit Service UUIDs (0x03)
        XCTAssertEqual(structures.first(where: { $0.type == 0x03 })?.payload, Data([0xD2, 0xFC]))
        // TX Power (0x0A)
        XCTAssertEqual(structures.first(where: { $0.type == 0x0A })?.payload, Data([UInt8(bitPattern: Int8(-8))]))
        // Complete Local Name (0x09)
        XCTAssertEqual(structures.first(where: { $0.type == 0x09 })?.payload, Data("TempSensor".utf8))
    }

    func testShortensLocalNameWhenApproaching62ByteLimit() {
        let encoded = BLEAdvertisementEncoder.encode(
            localName: String(repeating: "A", count: 80),
            manufacturerData: Data(repeating: 0x01, count: 40)
        )
        XCTAssertLessThanOrEqual(encoded.count, BLEAdvertisementEncoder.maxRawAdvertisementLength)

        var offset = 0
        var sawShortenedName = false
        while offset < encoded.count {
            let length = Int(encoded[offset])
            XCTAssertLessThanOrEqual(offset + 1 + length, encoded.count)
            if encoded[offset + 1] == 0x08 {
                sawShortenedName = true
            }
            offset += 1 + length
        }
        XCTAssertEqual(offset, encoded.count)
        XCTAssertTrue(sawShortenedName)
    }

    func testFallbackMACAddressIsDeterministicLocallyAdministeredUnicast() {
        let uuid = UUID(uuidString: "12345678-1234-5678-1234-567812345678")!
        let mac1 = BLEAdvertisementEncoder.fallbackMACAddress(for: uuid)
        let mac2 = BLEAdvertisementEncoder.fallbackMACAddress(for: uuid)
        XCTAssertEqual(mac1, mac2)

        let firstOctet = UInt8((mac1 >> 40) & 0xFF)
        XCTAssertEqual(firstOctet & 0x02, 0x02, "Locally administered bit must be set")
        XCTAssertEqual(firstOctet & 0x01, 0x00, "Multicast bit must be clear")
    }

    func testParseAndFormatMACAddress() {
        XCTAssertEqual(
            BLEAdvertisementEncoder.parseMACAddress(from: Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])),
            0xAABB_CCDD_EEFF
        )
        XCTAssertEqual(
            BLEAdvertisementEncoder.parseMACAddress(from: "aa:bb:cc:dd:ee:ff"),
            0xAABB_CCDD_EEFF
        )
        XCTAssertEqual(
            BLEAdvertisementEncoder.formatMACAddress(0xAABB_CCDD_EEFF),
            "AA:BB:CC:DD:EE:FF"
        )
        XCTAssertNil(BLEAdvertisementEncoder.parseMACAddress(from: Data([0x01, 0x02])))
        XCTAssertNil(BLEAdvertisementEncoder.parseMACAddress(from: "not-a-mac"))
    }
}
