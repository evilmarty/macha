import Foundation
import XCTest

@testable import MachaCore

final class PulseAudioProtocolTests: XCTestCase {
    func testFrameEncodeDecodeHandlesPartialAndMultipleFrames() throws {
        let frame1 = PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: Data([1, 2, 3, 4]))
        let frame2 = PulseAudioFrame(channel: 0, offsetHi: 0, offsetLo: 16, flags: 1, payload: Data([9, 8, 7]))
        let combined = frame1.encode() + frame2.encode()

        var partial = Data(combined.prefix(10))
        XCTAssertNil(try PulseAudioFrame.decode(from: &partial))

        partial.append(combined.dropFirst(10))
        let decoded1 = try PulseAudioFrame.decode(from: &partial)
        let decoded2 = try PulseAudioFrame.decode(from: &partial)
        XCTAssertEqual(decoded1, frame1)
        XCTAssertEqual(decoded2, frame2)
        XCTAssertTrue(partial.isEmpty)
    }

    func testTagWriterAndReaderRoundTripAllTypes() throws {
        var writer = PulseAudioTagWriter()
        writer.writeU32(0x1234_5678)
        writer.writeU8(42)
        writer.writeU64(0x0102_0304_0506_0708)
        writer.writeS64(-123_456_789)
        writer.writeBool(true)
        writer.writeBool(false)
        writer.writeString("macha_output.speakers")
        writer.writeString(nil)
        writer.writeArbitrary(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        let spec = PulseAudioSampleSpec(format: .s16le, channels: 2, rate: 48_000)
        writer.writeSampleSpec(spec)
        let map = PulseAudioChannelMap(positions: [1, 2])
        writer.writeChannelMap(map)
        let volume = PulseAudioCVolume(values: [PulseAudioCVolume.norm, PulseAudioCVolume.norm / 2])
        writer.writeCVolume(volume)
        writer.writeVolume(PulseAudioCVolume.norm)
        writer.writeUsec(20_000)
        let tv = PulseAudioTimeval(sec: 1_700_000_000, usec: 500_000)
        writer.writeTimeval(tv)
        let props: [String: Data] = ["application.name": Data("paplay\0".utf8)]
        writer.writeProplist(props)
        writer.writeFormatInfo(.pcm)

        var reader = PulseAudioTagReader(writer.data)
        XCTAssertEqual(try reader.readU32(), 0x1234_5678)
        XCTAssertEqual(try reader.readU8(), 42)
        XCTAssertEqual(try reader.readU64(), 0x0102_0304_0506_0708)
        XCTAssertEqual(try reader.readS64(), -123_456_789)
        XCTAssertEqual(try reader.readBool(), true)
        XCTAssertEqual(try reader.readBool(), false)
        XCTAssertEqual(try reader.readString(), "macha_output.speakers")
        XCTAssertNil(try reader.readString())
        XCTAssertEqual(try reader.readArbitrary(), Data([0xDE, 0xAD, 0xBE, 0xEF]))
        XCTAssertEqual(try reader.readSampleSpec(), spec)
        XCTAssertEqual(try reader.readChannelMap(), map)
        XCTAssertEqual(try reader.readCVolume(), volume)
        XCTAssertEqual(try reader.readVolume(), PulseAudioCVolume.norm)
        XCTAssertEqual(try reader.readUsec(), 20_000)
        XCTAssertEqual(try reader.readTimeval(), tv)
        XCTAssertEqual(try reader.readProplist(), props)
        XCTAssertEqual(try reader.readFormatInfo(), .pcm)
        XCTAssertTrue(reader.isAtEnd)
    }

    func testPCMConverterS16LEToFloat32() {
        var pcm = Data()
        let samples: [Int16] = [0, 16384, -32768]
        for sample in samples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        let converted = PulseAudioPCMConverter.toFloat32(pcm, format: .s16le, gain: 0.5)
        XCTAssertEqual(converted.count, samples.count * 4)
        let floats: [Float] = converted.withUnsafeBytes { raw in
            (0..<samples.count).map {
                Float(bitPattern: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self).littleEndian)
            }
        }
        XCTAssertEqual(floats[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(floats[1], 0.25, accuracy: 0.0001)
        XCTAssertEqual(floats[2], -0.5, accuracy: 0.0001)
    }

    func testPCMConverterFloat32ToS16LE() {
        var input = Data()
        for value: Float in [0.0, 0.5, -1.0, 1.0] {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { input.append(contentsOf: $0) }
        }
        let encoded = PulseAudioPCMConverter.fromFloat32(input, format: .s16le)
        XCTAssertEqual(encoded.count, 8)
        let samples: [Int16] = encoded.withUnsafeBytes { raw in
            (0..<4).map {
                Int16(bitPattern: raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self).littleEndian)
            }
        }
        XCTAssertEqual(samples, [0, 16384, -32768, 32767])
    }
}
