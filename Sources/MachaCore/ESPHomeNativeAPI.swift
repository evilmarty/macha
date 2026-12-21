import Foundation

enum ESPHomeProtoError: LocalizedError, Equatable {
    case truncatedVarint
    case varintOverflow
    case truncatedField
    case invalidWireType(UInt64)
    case invalidPreamble(UInt8)
    case frameTooLarge(Int)

    var errorDescription: String? {
        switch self {
        case .truncatedVarint: "Unexpected end of protobuf varint."
        case .varintOverflow: "Protobuf varint exceeds 64 bits."
        case .truncatedField: "Unexpected end of protobuf field."
        case .invalidWireType(let wire): "Unsupported protobuf wire type \(wire)."
        case .invalidPreamble(let byte): "Unsupported ESPHome frame preamble 0x\(String(format: "%02x", byte))."
        case .frameTooLarge(let size): "ESPHome frame size \(size) exceeds limit."
        }
    }
}

struct ProtoWriter: Sendable {
    private(set) var data = Data()

    mutating func writeVarint(_ value: UInt64) {
        var remaining = value
        while remaining >= 0x80 {
            data.append(UInt8((remaining & 0x7F) | 0x80))
            remaining >>= 7
        }
        data.append(UInt8(remaining))
    }

    mutating func writeTag(field: UInt32, wireType: UInt8) {
        writeVarint((UInt64(field) << 3) | UInt64(wireType))
    }

    mutating func writeUInt32(field: UInt32, value: UInt32, force: Bool = false) {
        guard force || value != 0 else { return }
        writeTag(field: field, wireType: 0)
        writeVarint(UInt64(value))
    }

    mutating func writeUInt64(field: UInt32, value: UInt64, force: Bool = false) {
        guard force || value != 0 else { return }
        writeTag(field: field, wireType: 0)
        writeVarint(value)
    }

    mutating func writeSInt32(field: UInt32, value: Int32, force: Bool = false) {
        guard force || value != 0 else { return }
        let zigzag = UInt32(bitPattern: (value << 1) ^ (value >> 31))
        writeTag(field: field, wireType: 0)
        writeVarint(UInt64(zigzag))
    }

    mutating func writeInt32(field: UInt32, value: Int32, force: Bool = false) {
        guard force || value != 0 else { return }
        writeTag(field: field, wireType: 0)
        writeVarint(UInt64(bitPattern: Int64(value)))
    }

    mutating func writeBool(field: UInt32, value: Bool, force: Bool = false) {
        guard force || value else { return }
        writeTag(field: field, wireType: 0)
        data.append(value ? 1 : 0)
    }

    mutating func writeString(field: UInt32, value: String, force: Bool = false) {
        guard force || !value.isEmpty else { return }
        writeBytes(field: field, value: Data(value.utf8), force: force)
    }

    mutating func writeBytes(field: UInt32, value: Data, force: Bool = false) {
        guard force || !value.isEmpty else { return }
        writeTag(field: field, wireType: 2)
        writeVarint(UInt64(value.count))
        data.append(value)
    }

    mutating func writeMessage(field: UInt32, _ body: (inout ProtoWriter) -> Void) {
        var nested = ProtoWriter()
        body(&nested)
        writeTag(field: field, wireType: 2)
        writeVarint(UInt64(nested.data.count))
        data.append(nested.data)
    }
}

struct ProtoReader {
    private let bytes: [UInt8]
    private(set) var offset: Int = 0

    init(_ data: Data) {
        self.bytes = Array(data)
    }

    var isAtEnd: Bool {
        offset >= bytes.count
    }

    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            if shift == 63 && byte > 1 {
                throw ESPHomeProtoError.varintOverflow
            }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 {
                return result
            }
            shift += 7
            if shift >= 64 {
                throw ESPHomeProtoError.varintOverflow
            }
        }
        throw ESPHomeProtoError.truncatedVarint
    }

    mutating func readTag() throws -> (field: UInt32, wireType: UInt8)? {
        guard !isAtEnd else { return nil }
        let raw = try readVarint()
        let field = UInt32(truncatingIfNeeded: raw >> 3)
        let wireType = UInt8(raw & 0x07)
        return (field, wireType)
    }

    mutating func readBytes() throws -> Data {
        let length = try readVarint()
        guard length <= UInt64(bytes.count - offset) else {
            throw ESPHomeProtoError.truncatedField
        }
        let intLength = Int(length)
        let slice = Data(bytes[offset..<(offset + intLength)])
        offset += intLength
        return slice
    }

    mutating func readString() throws -> String {
        let raw = try readBytes()
        return String(decoding: raw, as: UTF8.self)
    }

    mutating func skipField(wireType: UInt8) throws {
        switch wireType {
        case 0:
            _ = try readVarint()
        case 1:
            guard offset + 8 <= bytes.count else { throw ESPHomeProtoError.truncatedField }
            offset += 8
        case 2:
            _ = try readBytes()
        case 5:
            guard offset + 4 <= bytes.count else { throw ESPHomeProtoError.truncatedField }
            offset += 4
        default:
            throw ESPHomeProtoError.invalidWireType(UInt64(wireType))
        }
    }

    static func decodeZigZag32(_ raw: UInt32) -> Int32 {
        Int32(bitPattern: (raw >> 1) ^ UInt32(bitPattern: -Int32(raw & 1)))
    }
}

enum ESPHomeMessageType: UInt32, Sendable {
    case helloRequest = 1
    case helloResponse = 2
    case authenticationRequest = 3
    case authenticationResponse = 4
    case disconnectRequest = 5
    case disconnectResponse = 6
    case pingRequest = 7
    case pingResponse = 8
    case deviceInfoRequest = 9
    case deviceInfoResponse = 10
    case listEntitiesRequest = 11
    case listEntitiesDoneResponse = 19
    case subscribeStatesRequest = 20
    case subscribeBluetoothLEAdvertisementsRequest = 66
    case bluetoothDeviceRequest = 68
    case bluetoothDeviceConnectionResponse = 69
    case bluetoothGATTGetServicesRequest = 70
    case bluetoothGATTGetServicesResponse = 71
    case bluetoothGATTGetServicesDoneResponse = 72
    case bluetoothGATTReadRequest = 73
    case bluetoothGATTReadResponse = 74
    case bluetoothGATTWriteRequest = 75
    case bluetoothGATTReadDescriptorRequest = 76
    case bluetoothGATTWriteDescriptorRequest = 77
    case bluetoothGATTNotifyRequest = 78
    case bluetoothGATTNotifyDataResponse = 79
    case subscribeBluetoothConnectionsFreeRequest = 80
    case bluetoothConnectionsFreeResponse = 81
    case bluetoothGATTErrorResponse = 82
    case bluetoothGATTWriteResponse = 83
    case bluetoothGATTNotifyResponse = 84
    case unsubscribeBluetoothLEAdvertisementsRequest = 87
    case bluetoothLERawAdvertisementsResponse = 93
    case bluetoothScannerStateResponse = 126
    case bluetoothScannerSetModeRequest = 127
}

enum ESPHomeBluetoothDeviceRequestType: UInt32, Sendable, Equatable {
    case connect = 0
    case disconnect = 1
    case pair = 2
    case unpair = 3
    case connectV3WithCache = 4
    case connectV3WithoutCache = 5
    case clearCache = 6
}

struct ESPHomeBluetoothGATTDescriptor: Sendable, Equatable {
    let uuid: (UInt64, UInt64)
    let handle: UInt32

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.uuid.0 == rhs.uuid.0 && lhs.uuid.1 == rhs.uuid.1 && lhs.handle == rhs.handle
    }
}

struct ESPHomeBluetoothGATTCharacteristic: Sendable, Equatable {
    let uuid: (UInt64, UInt64)
    let handle: UInt32
    let properties: UInt32
    let descriptors: [ESPHomeBluetoothGATTDescriptor]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.uuid.0 == rhs.uuid.0 && lhs.uuid.1 == rhs.uuid.1 && lhs.handle == rhs.handle
            && lhs.properties == rhs.properties && lhs.descriptors == rhs.descriptors
    }
}

struct ESPHomeBluetoothGATTService: Sendable, Equatable {
    let uuid: (UInt64, UInt64)
    let handle: UInt32
    let characteristics: [ESPHomeBluetoothGATTCharacteristic]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.uuid.0 == rhs.uuid.0 && lhs.uuid.1 == rhs.uuid.1 && lhs.handle == rhs.handle
            && lhs.characteristics == rhs.characteristics
    }
}

enum ESPHomeBluetoothUUID {
    static let bluetoothBaseMSB: UInt64 = 0x0000_0000_0000_1000
    static let bluetoothBaseLSB: UInt64 = 0x8000_0080_5F9B_34FB

    static func encode128Bit(_ data: Data) -> (UInt64, UInt64) {
        let bytes = Array(data)
        switch bytes.count {
        case 2:
            let short = (UInt64(bytes[0]) << 8) | UInt64(bytes[1])
            return ((short << 32) | bluetoothBaseMSB, bluetoothBaseLSB)
        case 4:
            let short = (UInt64(bytes[0]) << 24) | (UInt64(bytes[1]) << 16) | (UInt64(bytes[2]) << 8) | UInt64(bytes[3])
            return ((short << 32) | bluetoothBaseMSB, bluetoothBaseLSB)
        case 16:
            var msb: UInt64 = 0
            var lsb: UInt64 = 0
            for index in 0..<8 {
                msb = (msb << 8) | UInt64(bytes[index])
                lsb = (lsb << 8) | UInt64(bytes[index + 8])
            }
            return (msb, lsb)
        default:
            return (0, 0)
        }
    }
}

struct ESPHomeBluetoothProxyFeatureFlags: OptionSet, Sendable, Equatable {
    let rawValue: UInt32

    static let passiveScan = ESPHomeBluetoothProxyFeatureFlags(rawValue: 1 << 0)
    static let activeConnections = ESPHomeBluetoothProxyFeatureFlags(rawValue: 1 << 1)
    static let remoteCaching = ESPHomeBluetoothProxyFeatureFlags(rawValue: 1 << 2)
    static let pairing = ESPHomeBluetoothProxyFeatureFlags(rawValue: 1 << 3)
    static let cacheClearing = ESPHomeBluetoothProxyFeatureFlags(rawValue: 1 << 4)
    static let rawAdvertisements = ESPHomeBluetoothProxyFeatureFlags(rawValue: 1 << 5)
    static let stateAndMode = ESPHomeBluetoothProxyFeatureFlags(rawValue: 1 << 6)
    static let connectionParamsSetting = ESPHomeBluetoothProxyFeatureFlags(rawValue: 1 << 7)
}

public enum ESPHomeBluetoothScannerState: UInt32, Sendable, Equatable {
    case idle = 0
    case starting = 1
    case running = 2
    case failed = 3
    case stopping = 4
    case stopped = 5
}

public enum ESPHomeBluetoothScannerMode: UInt32, Sendable, Equatable {
    case passive = 0
    case active = 1
}

struct ESPHomeFrame: Sendable, Equatable {
    static let maxPayloadSize = 65_536

    let messageType: UInt32
    let payload: Data

    func encodePlaintext() -> Data {
        var out = Data()
        out.append(0x00)
        var header = ProtoWriter()
        header.writeVarint(UInt64(payload.count))
        header.writeVarint(UInt64(messageType))
        out.append(header.data)
        out.append(payload)
        return out
    }
}

struct ESPHomeFrameDecoder: Sendable {
    private var buffer = Data()

    mutating func append(_ data: Data) {
        buffer.append(data)
    }

    mutating func nextFrame() throws -> ESPHomeFrame? {
        guard !buffer.isEmpty else { return nil }
        let bytes = Array(buffer)
        guard bytes[0] == 0x00 else {
            throw ESPHomeProtoError.invalidPreamble(bytes[0])
        }
        var index = 1
        guard let payloadLength = try readVarintIfComplete(from: bytes, index: &index) else {
            return nil
        }
        guard payloadLength <= UInt64(ESPHomeFrame.maxPayloadSize) else {
            throw ESPHomeProtoError.frameTooLarge(Int(min(payloadLength, UInt64(Int.max))))
        }
        guard let messageType = try readVarintIfComplete(from: bytes, index: &index) else {
            return nil
        }
        let intLength = Int(payloadLength)
        guard bytes.count - index >= intLength else {
            return nil
        }
        let payload = Data(bytes[index..<(index + intLength)])
        buffer.removeFirst(index + intLength)
        return ESPHomeFrame(messageType: UInt32(truncatingIfNeeded: messageType), payload: payload)
    }

    private func readVarintIfComplete(from bytes: [UInt8], index: inout Int) throws -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var cursor = index
        while cursor < bytes.count {
            let byte = bytes[cursor]
            cursor += 1
            if shift == 63 && byte > 1 {
                throw ESPHomeProtoError.varintOverflow
            }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 {
                index = cursor
                return result
            }
            shift += 7
            if shift >= 64 {
                throw ESPHomeProtoError.varintOverflow
            }
        }
        return nil
    }
}

struct ESPHomeProxyIdentity: Sendable, Equatable {
    static let apiVersionMajor: UInt32 = 1
    static let apiVersionMinor: UInt32 = 10
    static let esphomeVersion = "2026.5.1"

    let name: String
    let friendlyName: String
    let macAddress: String
    let model: String
    let manufacturer: String
    let featureFlags: ESPHomeBluetoothProxyFeatureFlags

    init(
        name: String = "macha-bluetooth-proxy",
        friendlyName: String = "macHA Bluetooth Proxy",
        macAddress: String,
        model: String = "Mac",
        manufacturer: String = "Apple",
        featureFlags: ESPHomeBluetoothProxyFeatureFlags = [
            .passiveScan, .activeConnections, .rawAdvertisements, .stateAndMode,
        ]
    ) {
        self.name = name
        self.friendlyName = friendlyName
        self.macAddress = macAddress
        self.model = model
        self.manufacturer = manufacturer
        self.featureFlags = featureFlags
    }

    var compactMAC: String {
        macAddress.replacingOccurrences(of: ":", with: "").lowercased()
    }
}

enum ESPHomeSessionAction: Sendable, Equatable {
    case send(ESPHomeFrame)
    case subscribed(raw: Bool)
    case unsubscribed
    case subscribeConnectionsFree
    case deviceRequest(address: UInt64, type: ESPHomeBluetoothDeviceRequestType)
    case gattGetServices(address: UInt64)
    case gattRead(address: UInt64, handle: UInt32)
    case gattWrite(address: UInt64, handle: UInt32, response: Bool, data: Data)
    case gattReadDescriptor(address: UInt64, handle: UInt32)
    case gattWriteDescriptor(address: UInt64, handle: UInt32, data: Data)
    case gattNotify(address: UInt64, handle: UInt32, enable: Bool)
    case scannerSetMode(ESPHomeBluetoothScannerMode)
    case close
}

struct ESPHomeSessionStateMachine: Sendable {
    let identity: ESPHomeProxyIdentity
    private(set) var hasSaidHello = false
    private(set) var isSubscribedToAdvertisements = false
    private(set) var isSubscribedToConnectionsFree = false
    private(set) var wantsRawAdvertisements = true
    private(set) var clientInfo = ""

    init(identity: ESPHomeProxyIdentity) {
        self.identity = identity
    }

    mutating func handle(
        _ frame: ESPHomeFrame,
        scannerState: ESPHomeBluetoothScannerState,
        scannerMode: ESPHomeBluetoothScannerMode
    ) throws -> [ESPHomeSessionAction] {
        guard let type = ESPHomeMessageType(rawValue: frame.messageType) else {
            return []
        }
        switch type {
        case .helloRequest:
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                if field == 1 && wireType == 2 {
                    clientInfo = try reader.readString()
                } else {
                    try reader.skipField(wireType: wireType)
                }
            }
            hasSaidHello = true
            return [.send(Self.encodeHelloResponse(identity: identity))]

        case .authenticationRequest:
            var writer = ProtoWriter()
            writer.writeBool(field: 1, value: false)
            return [
                .send(
                    ESPHomeFrame(
                        messageType: ESPHomeMessageType.authenticationResponse.rawValue,
                        payload: writer.data))
            ]

        case .disconnectRequest:
            return [
                .send(ESPHomeFrame(messageType: ESPHomeMessageType.disconnectResponse.rawValue, payload: Data())),
                .close,
            ]

        case .disconnectResponse:
            return [.close]

        case .pingRequest:
            return [.send(ESPHomeFrame(messageType: ESPHomeMessageType.pingResponse.rawValue, payload: Data()))]

        case .pingResponse:
            return []

        case .deviceInfoRequest:
            return [.send(Self.encodeDeviceInfoResponse(identity: identity))]

        case .listEntitiesRequest:
            return [
                .send(
                    ESPHomeFrame(
                        messageType: ESPHomeMessageType.listEntitiesDoneResponse.rawValue,
                        payload: Data()))
            ]

        case .subscribeStatesRequest:
            return []

        case .subscribeBluetoothLEAdvertisementsRequest:
            var flags: UInt32 = 0
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                if field == 1 && wireType == 0 {
                    flags = UInt32(truncatingIfNeeded: try reader.readVarint())
                } else {
                    try reader.skipField(wireType: wireType)
                }
            }
            isSubscribedToAdvertisements = true
            wantsRawAdvertisements = (flags & 1) != 0 || flags == 0
            return [
                .subscribed(raw: wantsRawAdvertisements),
                .send(Self.encodeScannerStateResponse(state: scannerState, mode: scannerMode)),
            ]

        case .unsubscribeBluetoothLEAdvertisementsRequest:
            isSubscribedToAdvertisements = false
            return [.unsubscribed]

        case .subscribeBluetoothConnectionsFreeRequest:
            isSubscribedToConnectionsFree = true
            return [.subscribeConnectionsFree]

        case .bluetoothDeviceRequest:
            var address: UInt64 = 0
            var requestTypeRaw: UInt32 = 0
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                switch (field, wireType) {
                case (1, 0): address = try reader.readVarint()
                case (2, 0): requestTypeRaw = UInt32(truncatingIfNeeded: try reader.readVarint())
                default: try reader.skipField(wireType: wireType)
                }
            }
            guard let requestType = ESPHomeBluetoothDeviceRequestType(rawValue: requestTypeRaw) else {
                return []
            }
            return [.deviceRequest(address: address, type: requestType)]

        case .bluetoothGATTGetServicesRequest:
            var address: UInt64 = 0
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                if field == 1 && wireType == 0 {
                    address = try reader.readVarint()
                } else {
                    try reader.skipField(wireType: wireType)
                }
            }
            return [.gattGetServices(address: address)]

        case .bluetoothGATTReadRequest:
            var address: UInt64 = 0
            var handle: UInt32 = 0
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                switch (field, wireType) {
                case (1, 0): address = try reader.readVarint()
                case (2, 0): handle = UInt32(truncatingIfNeeded: try reader.readVarint())
                default: try reader.skipField(wireType: wireType)
                }
            }
            return [.gattRead(address: address, handle: handle)]

        case .bluetoothGATTWriteRequest:
            var address: UInt64 = 0
            var handle: UInt32 = 0
            var response = false
            var data = Data()
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                switch (field, wireType) {
                case (1, 0): address = try reader.readVarint()
                case (2, 0): handle = UInt32(truncatingIfNeeded: try reader.readVarint())
                case (3, 0): response = try reader.readVarint() != 0
                case (4, 2): data = try reader.readBytes()
                default: try reader.skipField(wireType: wireType)
                }
            }
            return [.gattWrite(address: address, handle: handle, response: response, data: data)]

        case .bluetoothGATTReadDescriptorRequest:
            var address: UInt64 = 0
            var handle: UInt32 = 0
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                switch (field, wireType) {
                case (1, 0): address = try reader.readVarint()
                case (2, 0): handle = UInt32(truncatingIfNeeded: try reader.readVarint())
                default: try reader.skipField(wireType: wireType)
                }
            }
            return [.gattReadDescriptor(address: address, handle: handle)]

        case .bluetoothGATTWriteDescriptorRequest:
            var address: UInt64 = 0
            var handle: UInt32 = 0
            var data = Data()
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                switch (field, wireType) {
                case (1, 0): address = try reader.readVarint()
                case (2, 0): handle = UInt32(truncatingIfNeeded: try reader.readVarint())
                case (3, 2): data = try reader.readBytes()
                default: try reader.skipField(wireType: wireType)
                }
            }
            return [.gattWriteDescriptor(address: address, handle: handle, data: data)]

        case .bluetoothGATTNotifyRequest:
            var address: UInt64 = 0
            var handle: UInt32 = 0
            var enable = false
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                switch (field, wireType) {
                case (1, 0): address = try reader.readVarint()
                case (2, 0): handle = UInt32(truncatingIfNeeded: try reader.readVarint())
                case (3, 0): enable = try reader.readVarint() != 0
                default: try reader.skipField(wireType: wireType)
                }
            }
            return [.gattNotify(address: address, handle: handle, enable: enable)]

        case .bluetoothScannerSetModeRequest:
            var modeRaw: UInt32 = 0
            var reader = ProtoReader(frame.payload)
            while let (field, wireType) = try reader.readTag() {
                if field == 1 && wireType == 0 {
                    modeRaw = UInt32(truncatingIfNeeded: try reader.readVarint())
                } else {
                    try reader.skipField(wireType: wireType)
                }
            }
            if let mode = ESPHomeBluetoothScannerMode(rawValue: modeRaw) {
                return [.scannerSetMode(mode)]
            }
            return []

        case .helloResponse, .authenticationResponse, .deviceInfoResponse,
            .listEntitiesDoneResponse, .bluetoothLERawAdvertisementsResponse,
            .bluetoothScannerStateResponse, .bluetoothDeviceConnectionResponse,
            .bluetoothGATTGetServicesResponse, .bluetoothGATTGetServicesDoneResponse,
            .bluetoothGATTReadResponse, .bluetoothGATTNotifyDataResponse,
            .bluetoothConnectionsFreeResponse, .bluetoothGATTErrorResponse,
            .bluetoothGATTWriteResponse, .bluetoothGATTNotifyResponse:
            return []
        }
    }

    static func encodeHelloResponse(identity: ESPHomeProxyIdentity) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt32(field: 1, value: ESPHomeProxyIdentity.apiVersionMajor)
        writer.writeUInt32(field: 2, value: ESPHomeProxyIdentity.apiVersionMinor)
        writer.writeString(field: 3, value: "macHA \(ESPHomeProxyIdentity.esphomeVersion)", force: true)
        writer.writeString(field: 4, value: identity.name, force: true)
        return ESPHomeFrame(messageType: ESPHomeMessageType.helloResponse.rawValue, payload: writer.data)
    }

    static func encodeDeviceInfoResponse(identity: ESPHomeProxyIdentity) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeString(field: 2, value: identity.name, force: true)
        writer.writeString(field: 3, value: identity.macAddress, force: true)
        writer.writeString(field: 4, value: ESPHomeProxyIdentity.esphomeVersion, force: true)
        writer.writeString(field: 6, value: identity.model, force: true)
        writer.writeString(field: 12, value: identity.manufacturer, force: true)
        writer.writeString(field: 13, value: identity.friendlyName, force: true)
        writer.writeUInt32(field: 15, value: identity.featureFlags.rawValue)
        writer.writeString(field: 18, value: identity.macAddress, force: true)
        return ESPHomeFrame(messageType: ESPHomeMessageType.deviceInfoResponse.rawValue, payload: writer.data)
    }

    static func encodeRawAdvertisementsResponse(_ advertisements: [BLEAdvertisement]) -> ESPHomeFrame {
        var writer = ProtoWriter()
        for ad in advertisements {
            writer.writeMessage(field: 1) { entry in
                entry.writeUInt64(field: 1, value: ad.address, force: true)
                entry.writeSInt32(field: 2, value: ad.rssi, force: true)
                entry.writeUInt32(field: 3, value: UInt32(ad.addressType))
                entry.writeBytes(field: 4, value: ad.data, force: true)
            }
        }
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothLERawAdvertisementsResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodeScannerStateResponse(
        state: ESPHomeBluetoothScannerState,
        mode: ESPHomeBluetoothScannerMode
    ) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt32(field: 1, value: state.rawValue)
        writer.writeUInt32(field: 2, value: mode.rawValue)
        writer.writeUInt32(field: 3, value: mode.rawValue)
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothScannerStateResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodePingRequest() -> ESPHomeFrame {
        ESPHomeFrame(messageType: ESPHomeMessageType.pingRequest.rawValue, payload: Data())
    }

    static func encodeConnectionsFreeResponse(
        free: UInt32,
        limit: UInt32,
        allocated: [UInt64]
    ) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt32(field: 1, value: free)
        writer.writeUInt32(field: 2, value: limit)
        for address in allocated {
            writer.writeUInt64(field: 3, value: address, force: true)
        }
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothConnectionsFreeResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodeDeviceConnectionResponse(
        address: UInt64,
        connected: Bool,
        mtu: UInt32,
        error: Int32
    ) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt64(field: 1, value: address)
        writer.writeBool(field: 2, value: connected)
        writer.writeUInt32(field: 3, value: mtu)
        writer.writeInt32(field: 4, value: error)
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothDeviceConnectionResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodeGATTGetServicesResponse(
        address: UInt64,
        services: [ESPHomeBluetoothGATTService]
    ) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt64(field: 1, value: address)
        for service in services {
            writer.writeMessage(field: 2) { svc in
                svc.writeUInt64(field: 1, value: service.uuid.0, force: true)
                svc.writeUInt64(field: 1, value: service.uuid.1, force: true)
                svc.writeUInt32(field: 2, value: service.handle)
                for characteristic in service.characteristics {
                    svc.writeMessage(field: 3) { chr in
                        chr.writeUInt64(field: 1, value: characteristic.uuid.0, force: true)
                        chr.writeUInt64(field: 1, value: characteristic.uuid.1, force: true)
                        chr.writeUInt32(field: 2, value: characteristic.handle)
                        chr.writeUInt32(field: 3, value: characteristic.properties)
                        for descriptor in characteristic.descriptors {
                            chr.writeMessage(field: 4) { desc in
                                desc.writeUInt64(field: 1, value: descriptor.uuid.0, force: true)
                                desc.writeUInt64(field: 1, value: descriptor.uuid.1, force: true)
                                desc.writeUInt32(field: 2, value: descriptor.handle)
                            }
                        }
                    }
                }
            }
        }
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothGATTGetServicesResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodeGATTGetServicesDoneResponse(address: UInt64) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt64(field: 1, value: address)
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothGATTGetServicesDoneResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodeGATTReadResponse(address: UInt64, handle: UInt32, data: Data) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt64(field: 1, value: address)
        writer.writeUInt32(field: 2, value: handle)
        writer.writeBytes(field: 3, value: data)
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothGATTReadResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodeGATTWriteResponse(address: UInt64, handle: UInt32) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt64(field: 1, value: address)
        writer.writeUInt32(field: 2, value: handle)
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothGATTWriteResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodeGATTNotifyResponse(address: UInt64, handle: UInt32) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt64(field: 1, value: address)
        writer.writeUInt32(field: 2, value: handle)
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothGATTNotifyResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodeGATTNotifyDataResponse(address: UInt64, handle: UInt32, data: Data) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt64(field: 1, value: address)
        writer.writeUInt32(field: 2, value: handle)
        writer.writeBytes(field: 3, value: data)
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothGATTNotifyDataResponse.rawValue,
            payload: writer.data
        )
    }

    static func encodeGATTErrorResponse(address: UInt64, handle: UInt32, error: Int32) -> ESPHomeFrame {
        var writer = ProtoWriter()
        writer.writeUInt64(field: 1, value: address)
        writer.writeUInt32(field: 2, value: handle)
        writer.writeInt32(field: 3, value: error)
        return ESPHomeFrame(
            messageType: ESPHomeMessageType.bluetoothGATTErrorResponse.rawValue,
            payload: writer.data
        )
    }
}
