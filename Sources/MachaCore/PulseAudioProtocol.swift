import Foundation

enum PulseAudioError: Error, Equatable, Sendable {
    case truncatedFrame
    case frameTooLarge(UInt32)
    case unexpectedTag(expected: UInt8, actual: UInt8)
    case unexpectedEOF
    case invalidUTF8
    case invalidFormat
}

enum PulseAudioCommand: UInt32, Sendable {
    case error = 0
    case timeout = 1
    case reply = 2
    case createPlaybackStream = 3
    case deletePlaybackStream = 4
    case createRecordStream = 5
    case deleteRecordStream = 6
    case exit = 7
    case auth = 8
    case setClientName = 9
    case lookupSink = 10
    case lookupSource = 11
    case drainPlaybackStream = 12
    case stat = 13
    case getPlaybackLatency = 14
    case getRecordLatency = 15
    case getServerInfo = 20
    case getSinkInfo = 21
    case getSinkInfoList = 22
    case getSourceInfo = 23
    case getSourceInfoList = 24
    case setSinkInputVolume = 36
    case corkPlaybackStream = 41
    case flushPlaybackStream = 42
    case triggerPlaybackStream = 43
    case setPlaybackStreamName = 44
    case corkRecordStream = 45
    case flushRecordStream = 46
    case setRecordStreamName = 47
    case prebufPlaybackStream = 51
    case request = 61
    case underflow = 64
    case playbackStreamKilled = 65
    case setSinkInputMute = 67
    case subscribe = 68
    case subscribeEvent = 69
    case setPlaybackStreamBufferAttr = 73
    case setRecordStreamBufferAttr = 74
    case updatePlaybackStreamProplist = 78
    case updateRecordStreamProplist = 79
    case started = 86
    case `extension` = 87
    case enableSrbchannel = 90
    case disableSrbchannel = 91
}

enum PulseAudioErrorCode: UInt32, Sendable {
    case ok = 0
    case access = 1
    case command = 2
    case invalid = 3
    case exist = 4
    case noEntity = 5
    case connectionRefused = 6
    case `protocol` = 7
    case timeout = 8
    case authKey = 9
    case `internal` = 10
    case notSupported = 19
}

enum PulseAudioSampleFormat: UInt8, Equatable, Sendable {
    case u8 = 0
    case alaw = 1
    case ulaw = 2
    case s16le = 3
    case s16be = 4
    case float32le = 5
    case float32be = 6
    case s32le = 7
    case s32be = 8
    case s24le = 9
    case s24be = 10
    // swift-format-ignore: AlwaysUseLowerCamelCase
    case s24_32le = 11
    // swift-format-ignore: AlwaysUseLowerCamelCase
    case s24_32be = 12

    var bytesPerSample: Int {
        switch self {
        case .u8, .alaw, .ulaw: 1
        case .s16le, .s16be: 2
        case .s24le, .s24be: 3
        case .float32le, .float32be, .s32le, .s32be, .s24_32le, .s24_32be: 4
        }
    }
}

struct PulseAudioSampleSpec: Equatable, Sendable {
    let format: PulseAudioSampleFormat
    let channels: UInt8
    let rate: UInt32

    static let defaultOutput = PulseAudioSampleSpec(format: .s16le, channels: 2, rate: 44_100)

    var frameSize: Int {
        format.bytesPerSample * max(1, Int(channels))
    }

    var bytesPerSecond: Int {
        frameSize * max(1, Int(rate))
    }

    var isValid: Bool {
        channels >= 1 && channels <= 32 && rate >= 1 && rate <= 384_000
    }
}

struct PulseAudioChannelMap: Equatable, Sendable {
    let positions: [UInt8]

    static func defaultMap(channels: UInt8) -> PulseAudioChannelMap {
        switch channels {
        case 1:
            return PulseAudioChannelMap(positions: [0])  // PA_CHANNEL_POSITION_MONO
        case 2:
            return PulseAudioChannelMap(positions: [1, 2])  // FRONT_LEFT, FRONT_RIGHT
        default:
            let count = max(1, min(Int(channels), 32))
            return PulseAudioChannelMap(positions: (0..<count).map { UInt8(min($0 + 1, 255)) })
        }
    }
}

struct PulseAudioCVolume: Equatable, Sendable {
    static let norm: UInt32 = 0x10000
    static let muted: UInt32 = 0

    let values: [UInt32]

    static func normal(channels: UInt8) -> PulseAudioCVolume {
        PulseAudioCVolume(values: Array(repeating: norm, count: max(1, Int(channels))))
    }

    var linearGain: Float {
        guard !values.isEmpty else { return 1.0 }
        let average = values.reduce(0.0) { $0 + Double($1) } / Double(values.count)
        let normalized = max(0.0, min(average / Double(Self.norm), 2.0))
        // PulseAudio maps cubic volume to linear amplitude (v^3).
        return Float(normalized * normalized * normalized)
    }
}

struct PulseAudioTimeval: Equatable, Sendable {
    let sec: UInt32
    let usec: UInt32

    static let zero = PulseAudioTimeval(sec: 0, usec: 0)

    static func now() -> PulseAudioTimeval {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return PulseAudioTimeval(
            sec: UInt32(truncatingIfNeeded: tv.tv_sec),
            usec: UInt32(truncatingIfNeeded: tv.tv_usec)
        )
    }
}

struct PulseAudioFormatInfo: Equatable, Sendable {
    static let encodingAny: UInt8 = 0
    static let encodingPCM: UInt8 = 1

    let encoding: UInt8
    let proplist: [String: Data]

    static let pcm = PulseAudioFormatInfo(encoding: encodingPCM, proplist: [:])
}

struct PulseAudioFrame: Equatable, Sendable {
    static let descriptorLength = 20
    static let commandChannel: UInt32 = 0xFFFF_FFFF
    static let maxPayloadLength: UInt32 = 16 * 1024 * 1024

    let channel: UInt32
    let offsetHi: UInt32
    let offsetLo: UInt32
    let flags: UInt32
    let payload: Data

    init(
        channel: UInt32,
        offsetHi: UInt32 = 0,
        offsetLo: UInt32 = 0,
        flags: UInt32 = 0,
        payload: Data
    ) {
        self.channel = channel
        self.offsetHi = offsetHi
        self.offsetLo = offsetLo
        self.flags = flags
        self.payload = payload
    }

    func encode() -> Data {
        var data = Data(capacity: Self.descriptorLength + payload.count)
        data.appendBigEndian(UInt32(payload.count))
        data.appendBigEndian(channel)
        data.appendBigEndian(offsetHi)
        data.appendBigEndian(offsetLo)
        data.appendBigEndian(flags)
        data.append(payload)
        return data
    }

    static func decode(from buffer: inout Data) throws -> PulseAudioFrame? {
        guard buffer.count >= descriptorLength else { return nil }
        let base = buffer.startIndex
        let length = buffer.readBigEndianUInt32(at: base)
        guard length <= maxPayloadLength else {
            throw PulseAudioError.frameTooLarge(length)
        }
        let total = descriptorLength + Int(length)
        guard buffer.count >= total else { return nil }
        let channel = buffer.readBigEndianUInt32(at: base + 4)
        let offsetHi = buffer.readBigEndianUInt32(at: base + 8)
        let offsetLo = buffer.readBigEndianUInt32(at: base + 12)
        let flags = buffer.readBigEndianUInt32(at: base + 16)
        let payload = Data(buffer[(base + descriptorLength)..<(base + total)])
        buffer.removeFirst(total)
        return PulseAudioFrame(
            channel: channel,
            offsetHi: offsetHi,
            offsetLo: offsetLo,
            flags: flags,
            payload: payload
        )
    }
}

enum PulseAudioTag {
    static let string: UInt8 = 0x74  // 't'
    static let stringNull: UInt8 = 0x4E  // 'N'
    static let u32: UInt8 = 0x4C  // 'L'
    static let u8: UInt8 = 0x42  // 'B'
    static let u64: UInt8 = 0x52  // 'R'
    static let s64: UInt8 = 0x72  // 'r'
    static let sampleSpec: UInt8 = 0x61  // 'a'
    static let arbitrary: UInt8 = 0x78  // 'x'
    static let boolTrue: UInt8 = 0x31  // '1'
    static let boolFalse: UInt8 = 0x30  // '0'
    static let timeval: UInt8 = 0x54  // 'T'
    static let usec: UInt8 = 0x55  // 'U'
    static let channelMap: UInt8 = 0x6D  // 'm'
    static let cvolume: UInt8 = 0x76  // 'v'
    static let proplist: UInt8 = 0x50  // 'P'
    static let volume: UInt8 = 0x56  // 'V'
    static let formatInfo: UInt8 = 0x66  // 'f'
}

struct PulseAudioTagWriter: Sendable {
    private(set) var data = Data()

    mutating func writeU32(_ value: UInt32) {
        data.append(PulseAudioTag.u32)
        data.appendBigEndian(value)
    }

    mutating func writeU8(_ value: UInt8) {
        data.append(PulseAudioTag.u8)
        data.append(value)
    }

    mutating func writeU64(_ value: UInt64) {
        data.append(PulseAudioTag.u64)
        data.appendBigEndian(value)
    }

    mutating func writeS64(_ value: Int64) {
        data.append(PulseAudioTag.s64)
        data.appendBigEndian(UInt64(bitPattern: value))
    }

    mutating func writeBool(_ value: Bool) {
        data.append(value ? PulseAudioTag.boolTrue : PulseAudioTag.boolFalse)
    }

    mutating func writeString(_ value: String?) {
        guard let value else {
            data.append(PulseAudioTag.stringNull)
            return
        }
        data.append(PulseAudioTag.string)
        data.append(contentsOf: value.utf8)
        data.append(0)
    }

    mutating func writeArbitrary(_ bytes: Data) {
        data.append(PulseAudioTag.arbitrary)
        data.appendBigEndian(UInt32(bytes.count))
        data.append(bytes)
    }

    mutating func writeSampleSpec(_ spec: PulseAudioSampleSpec) {
        data.append(PulseAudioTag.sampleSpec)
        data.append(spec.format.rawValue)
        data.append(spec.channels)
        data.appendBigEndian(spec.rate)
    }

    mutating func writeChannelMap(_ map: PulseAudioChannelMap) {
        data.append(PulseAudioTag.channelMap)
        data.append(UInt8(map.positions.count))
        data.append(contentsOf: map.positions)
    }

    mutating func writeCVolume(_ volume: PulseAudioCVolume) {
        data.append(PulseAudioTag.cvolume)
        data.append(UInt8(volume.values.count))
        for value in volume.values {
            data.appendBigEndian(value)
        }
    }

    mutating func writeVolume(_ value: UInt32) {
        data.append(PulseAudioTag.volume)
        data.appendBigEndian(value)
    }

    mutating func writeUsec(_ value: UInt64) {
        data.append(PulseAudioTag.usec)
        data.appendBigEndian(value)
    }

    mutating func writeTimeval(_ value: PulseAudioTimeval) {
        data.append(PulseAudioTag.timeval)
        data.appendBigEndian(value.sec)
        data.appendBigEndian(value.usec)
    }

    mutating func writeProplist(_ properties: [String: Data]) {
        data.append(PulseAudioTag.proplist)
        for (key, value) in properties.sorted(by: { $0.key < $1.key }) {
            writeString(key)
            writeU32(UInt32(value.count))
            writeArbitrary(value)
        }
        data.append(PulseAudioTag.stringNull)
    }

    mutating func writeFormatInfo(_ info: PulseAudioFormatInfo) {
        data.append(PulseAudioTag.formatInfo)
        writeU8(info.encoding)
        writeProplist(info.proplist)
    }
}

struct PulseAudioTagReader: Sendable {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var isAtEnd: Bool {
        offset >= data.endIndex
    }

    private mutating func readByte() throws -> UInt8 {
        guard offset < data.endIndex else { throw PulseAudioError.unexpectedEOF }
        let byte = data[offset]
        offset += 1
        return byte
    }

    private mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.endIndex else { throw PulseAudioError.unexpectedEOF }
        let slice = Data(data[offset..<(offset + count)])
        offset += count
        return slice
    }

    private mutating func expectTag(_ expected: UInt8) throws {
        let actual = try readByte()
        guard actual == expected else {
            throw PulseAudioError.unexpectedTag(expected: expected, actual: actual)
        }
    }

    private mutating func readRawUInt32() throws -> UInt32 {
        guard offset + 4 <= data.endIndex else { throw PulseAudioError.unexpectedEOF }
        let value = data.readBigEndianUInt32(at: offset)
        offset += 4
        return value
    }

    private mutating func readRawUInt64() throws -> UInt64 {
        guard offset + 8 <= data.endIndex else { throw PulseAudioError.unexpectedEOF }
        let hi = UInt64(data.readBigEndianUInt32(at: offset))
        let lo = UInt64(data.readBigEndianUInt32(at: offset + 4))
        offset += 8
        return (hi << 32) | lo
    }

    mutating func readU32() throws -> UInt32 {
        try expectTag(PulseAudioTag.u32)
        return try readRawUInt32()
    }

    mutating func readU8() throws -> UInt8 {
        try expectTag(PulseAudioTag.u8)
        return try readByte()
    }

    mutating func readU64() throws -> UInt64 {
        try expectTag(PulseAudioTag.u64)
        return try readRawUInt64()
    }

    mutating func readS64() throws -> Int64 {
        try expectTag(PulseAudioTag.s64)
        return Int64(bitPattern: try readRawUInt64())
    }

    mutating func readBool() throws -> Bool {
        let tag = try readByte()
        switch tag {
        case PulseAudioTag.boolTrue: return true
        case PulseAudioTag.boolFalse: return false
        default: throw PulseAudioError.unexpectedTag(expected: PulseAudioTag.boolTrue, actual: tag)
        }
    }

    mutating func readString() throws -> String? {
        let tag = try readByte()
        if tag == PulseAudioTag.stringNull {
            return nil
        }
        guard tag == PulseAudioTag.string else {
            throw PulseAudioError.unexpectedTag(expected: PulseAudioTag.string, actual: tag)
        }
        guard let nulIndex = data[offset...].firstIndex(of: 0) else {
            throw PulseAudioError.unexpectedEOF
        }
        let slice = data[offset..<nulIndex]
        offset = nulIndex + 1
        guard let string = String(data: slice, encoding: .utf8) else {
            throw PulseAudioError.invalidUTF8
        }
        return string
    }

    mutating func readArbitrary() throws -> Data {
        try expectTag(PulseAudioTag.arbitrary)
        let length = try readRawUInt32()
        return try readBytes(Int(length))
    }

    mutating func readSampleSpec() throws -> PulseAudioSampleSpec {
        try expectTag(PulseAudioTag.sampleSpec)
        let rawFormat = try readByte()
        let channels = try readByte()
        let rate = try readRawUInt32()
        guard let format = PulseAudioSampleFormat(rawValue: rawFormat) else {
            throw PulseAudioError.invalidFormat
        }
        return PulseAudioSampleSpec(format: format, channels: channels, rate: rate)
    }

    mutating func readChannelMap() throws -> PulseAudioChannelMap {
        try expectTag(PulseAudioTag.channelMap)
        let count = Int(try readByte())
        let bytes = try readBytes(count)
        return PulseAudioChannelMap(positions: Array(bytes))
    }

    mutating func readCVolume() throws -> PulseAudioCVolume {
        try expectTag(PulseAudioTag.cvolume)
        let count = Int(try readByte())
        var values: [UInt32] = []
        values.reserveCapacity(count)
        for _ in 0..<count {
            values.append(try readRawUInt32())
        }
        return PulseAudioCVolume(values: values)
    }

    mutating func readVolume() throws -> UInt32 {
        try expectTag(PulseAudioTag.volume)
        return try readRawUInt32()
    }

    mutating func readUsec() throws -> UInt64 {
        try expectTag(PulseAudioTag.usec)
        return try readRawUInt64()
    }

    mutating func readTimeval() throws -> PulseAudioTimeval {
        try expectTag(PulseAudioTag.timeval)
        let sec = try readRawUInt32()
        let usec = try readRawUInt32()
        return PulseAudioTimeval(sec: sec, usec: usec)
    }

    mutating func readProplist() throws -> [String: Data] {
        try expectTag(PulseAudioTag.proplist)
        var result: [String: Data] = [:]
        while let key = try readString() {
            _ = try readU32()  // declared length
            let value = try readArbitrary()
            result[key] = value
        }
        return result
    }

    mutating func readFormatInfo() throws -> PulseAudioFormatInfo {
        try expectTag(PulseAudioTag.formatInfo)
        let encoding = try readU8()
        let proplist = try readProplist()
        return PulseAudioFormatInfo(encoding: encoding, proplist: proplist)
    }
}

enum PulseAudioPCMConverter {
    /// Converts PulseAudio PCM bytes to interleaved 32-bit little-endian IEEE Float samples.
    static func toFloat32(_ input: Data, format: PulseAudioSampleFormat, gain: Float = 1.0) -> Data {
        let clampedGain = max(0.0, min(gain, 4.0))
        switch format {
        case .float32le:
            let sampleCount = input.count / 4
            guard sampleCount > 0 else { return Data() }
            if clampedGain == 1.0 {
                return Data(input.prefix(sampleCount * 4))
            }
            var out = Data(count: sampleCount * 4)
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let value = Float(bitPattern: bits) * clampedGain
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .float32be:
            let sampleCount = input.count / 4
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).bigEndian
                        let value = Float(bitPattern: bits) * clampedGain
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s16le:
            let sampleCount = input.count / 2
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            let scale: Float = clampedGain / 32768.0
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let sample = Int16(
                            bitPattern: src.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self).littleEndian)
                        let value = Float(sample) * scale
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s16be:
            let sampleCount = input.count / 2
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            let scale: Float = clampedGain / 32768.0
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let sample = Int16(
                            bitPattern: src.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self).bigEndian)
                        let value = Float(sample) * scale
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s32le:
            let sampleCount = input.count / 4
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            let scale: Float = clampedGain / 2147483648.0
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let sample = Int32(
                            bitPattern: src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian)
                        let value = Float(sample) * scale
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s32be:
            let sampleCount = input.count / 4
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            let scale: Float = clampedGain / 2147483648.0
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let sample = Int32(
                            bitPattern: src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).bigEndian)
                        let value = Float(sample) * scale
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .u8:
            let sampleCount = input.count
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            let scale: Float = clampedGain / 128.0
            input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                    for i in 0..<sampleCount {
                        let sample = Int(src[i]) - 128
                        let value = Float(sample) * scale
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s24le:
            let sampleCount = input.count / 3
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            let scale: Float = clampedGain / 8388608.0
            input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                    for i in 0..<sampleCount {
                        let b0 = Int32(src[i * 3])
                        let b1 = Int32(src[i * 3 + 1]) << 8
                        let b2 = Int32(Int8(bitPattern: src[i * 3 + 2])) << 16
                        let value = Float(b0 | b1 | b2) * scale
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s24be:
            let sampleCount = input.count / 3
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            let scale: Float = clampedGain / 8388608.0
            input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                    for i in 0..<sampleCount {
                        let b0 = Int32(Int8(bitPattern: src[i * 3])) << 16
                        let b1 = Int32(src[i * 3 + 1]) << 8
                        let b2 = Int32(src[i * 3 + 2])
                        let value = Float(b0 | b1 | b2) * scale
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s24_32le:
            let sampleCount = input.count / 4
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            let scale: Float = clampedGain / 8388608.0
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let raw = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let signed = Int32(bitPattern: raw << 8) >> 8
                        let value = Float(signed) * scale
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s24_32be:
            let sampleCount = input.count / 4
            guard sampleCount > 0 else { return Data() }
            var out = Data(count: sampleCount * 4)
            let scale: Float = clampedGain / 8388608.0
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let raw = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).bigEndian
                        let signed = Int32(bitPattern: raw << 8) >> 8
                        let value = Float(signed) * scale
                        dst.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .alaw, .ulaw:
            return Data()
        }
    }

    /// Converts interleaved 32-bit little-endian IEEE Float samples to PulseAudio PCM bytes.
    static func fromFloat32(_ input: Data, format: PulseAudioSampleFormat) -> Data {
        let sampleCount = input.count / 4
        guard sampleCount > 0 else { return Data() }
        switch format {
        case .float32le:
            return Data(input.prefix(sampleCount * 4))

        case .float32be:
            var out = Data(count: sampleCount * 4)
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        dst.storeBytes(of: bits.bigEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s16le:
            var out = Data(count: sampleCount * 2)
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let clamped = max(-1.0, min(1.0, Float(bitPattern: bits)))
                        let scaled = clamped >= 1.0 ? Int16.max : Int16(clamped * 32768.0)
                        dst.storeBytes(of: scaled.littleEndian, toByteOffset: i * 2, as: Int16.self)
                    }
                }
            }
            return out

        case .s16be:
            var out = Data(count: sampleCount * 2)
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let clamped = max(-1.0, min(1.0, Float(bitPattern: bits)))
                        let scaled = clamped >= 1.0 ? Int16.max : Int16(clamped * 32768.0)
                        dst.storeBytes(of: scaled.bigEndian, toByteOffset: i * 2, as: Int16.self)
                    }
                }
            }
            return out

        case .s32le:
            var out = Data(count: sampleCount * 4)
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let clamped = max(-1.0, min(1.0, Double(Float(bitPattern: bits))))
                        let scaled = clamped >= 1.0 ? Int32.max : Int32(clamped * 2147483648.0)
                        dst.storeBytes(of: scaled.littleEndian, toByteOffset: i * 4, as: Int32.self)
                    }
                }
            }
            return out

        case .s32be:
            var out = Data(count: sampleCount * 4)
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let clamped = max(-1.0, min(1.0, Double(Float(bitPattern: bits))))
                        let scaled = clamped >= 1.0 ? Int32.max : Int32(clamped * 2147483648.0)
                        dst.storeBytes(of: scaled.bigEndian, toByteOffset: i * 4, as: Int32.self)
                    }
                }
            }
            return out

        case .u8:
            var out = Data(count: sampleCount)
            input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let clamped = max(-1.0, min(1.0, Float(bitPattern: bits)))
                        let scaled = max(0, min(255, Int((clamped * 128.0) + 128.0)))
                        dst[i] = UInt8(scaled)
                    }
                }
            }
            return out

        case .s24le:
            var out = Data(count: sampleCount * 3)
            input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let clamped = max(-1.0, min(1.0, Double(Float(bitPattern: bits))))
                        let scaled = clamped >= 1.0 ? Int32(8_388_607) : Int32(clamped * 8388608.0)
                        dst[i * 3] = UInt8(truncatingIfNeeded: scaled)
                        dst[i * 3 + 1] = UInt8(truncatingIfNeeded: scaled >> 8)
                        dst[i * 3 + 2] = UInt8(truncatingIfNeeded: scaled >> 16)
                    }
                }
            }
            return out

        case .s24be:
            var out = Data(count: sampleCount * 3)
            input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let clamped = max(-1.0, min(1.0, Double(Float(bitPattern: bits))))
                        let scaled = clamped >= 1.0 ? Int32(8_388_607) : Int32(clamped * 8388608.0)
                        dst[i * 3] = UInt8(truncatingIfNeeded: scaled >> 16)
                        dst[i * 3 + 1] = UInt8(truncatingIfNeeded: scaled >> 8)
                        dst[i * 3 + 2] = UInt8(truncatingIfNeeded: scaled)
                    }
                }
            }
            return out

        case .s24_32le:
            var out = Data(count: sampleCount * 4)
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let clamped = max(-1.0, min(1.0, Double(Float(bitPattern: bits))))
                        let scaled = clamped >= 1.0 ? Int32(8_388_607) : Int32(clamped * 8388608.0)
                        let packed = UInt32(bitPattern: scaled) & 0x00FF_FFFF
                        dst.storeBytes(of: packed.littleEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .s24_32be:
            var out = Data(count: sampleCount * 4)
            input.withUnsafeBytes { src in
                out.withUnsafeMutableBytes { dst in
                    for i in 0..<sampleCount {
                        let bits = src.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).littleEndian
                        let clamped = max(-1.0, min(1.0, Double(Float(bitPattern: bits))))
                        let scaled = clamped >= 1.0 ? Int32(8_388_607) : Int32(clamped * 8388608.0)
                        let packed = UInt32(bitPattern: scaled) & 0x00FF_FFFF
                        dst.storeBytes(of: packed.bigEndian, toByteOffset: i * 4, as: UInt32.self)
                    }
                }
            }
            return out

        case .alaw, .ulaw:
            return Data()
        }
    }
}

extension Data {
    fileprivate mutating func appendBigEndian(_ value: UInt32) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    fileprivate mutating func appendBigEndian(_ value: UInt64) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    fileprivate func readBigEndianUInt32(at index: Int) -> UInt32 {
        let b0 = UInt32(self[index]) << 24
        let b1 = UInt32(self[index + 1]) << 16
        let b2 = UInt32(self[index + 2]) << 8
        let b3 = UInt32(self[index + 3])
        return b0 | b1 | b2 | b3
    }
}
