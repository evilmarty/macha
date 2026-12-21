import CoreBluetooth
import CryptoKit
import Foundation
import os

struct BLEAdvertisement: Sendable, Equatable {
    let address: UInt64
    let addressType: UInt8
    let rssi: Int32
    let data: Data
}

enum BluetoothScannerEvent: Sendable, Equatable {
    case advertisement(BLEAdvertisement)
    case stateChanged(ESPHomeBluetoothScannerState, ESPHomeBluetoothScannerMode)
    case connectionsFreeChanged(free: UInt32, limit: UInt32, allocated: [UInt64])
    case connectionChanged(address: UInt64, connected: Bool, mtu: UInt32, error: Int32)
    case gattServices(address: UInt64, services: [ESPHomeBluetoothGATTService])
    case gattServicesDone(address: UInt64)
    case gattReadResponse(address: UInt64, handle: UInt32, data: Data)
    case gattWriteResponse(address: UInt64, handle: UInt32)
    case gattNotifyResponse(address: UInt64, handle: UInt32)
    case gattNotifyData(address: UInt64, handle: UInt32, data: Data)
    case gattError(address: UInt64, handle: UInt32, error: Int32)
    case warning(String)
}

protocol BluetoothScannerBackend: Sendable {
    var currentState: ESPHomeBluetoothScannerState { get }
    var currentMode: ESPHomeBluetoothScannerMode { get }
    var supportsPassiveScan: Bool { get }
    var maxConnections: UInt32 { get }
    func setEventHandler(_ handler: (@Sendable (BluetoothScannerEvent) -> Void)?)
    func startScanning()
    func stopScanning()
    func setScanMode(_ mode: ESPHomeBluetoothScannerMode)
    func requestConnectionsFree()
    func connect(address: UInt64)
    func disconnect(address: UInt64)
    func getServices(address: UInt64)
    func readCharacteristic(address: UInt64, handle: UInt32)
    func writeCharacteristic(address: UInt64, handle: UInt32, response: Bool, data: Data)
    func readDescriptor(address: UInt64, handle: UInt32)
    func writeDescriptor(address: UInt64, handle: UInt32, data: Data)
    func setNotify(address: UInt64, handle: UInt32, enable: Bool)
    func disconnectAll()
}

enum BLEAdvertisementEncoder {
    static let maxRawAdvertisementLength = 62

    static func encode(
        localName: String? = nil,
        txPowerLevel: Int? = nil,
        isConnectable: Bool? = nil,
        serviceUUIDs: [Data] = [],
        serviceData: [(uuid: Data, payload: Data)] = [],
        manufacturerData: Data? = nil,
        maxLength: Int = maxRawAdvertisementLength
    ) -> Data {
        var result = Data()

        func appendAD(type: UInt8, payload: Data) {
            let entryLength = 2 + payload.count
            guard payload.count <= 254, result.count + entryLength <= maxLength else { return }
            result.append(UInt8(payload.count + 1))
            result.append(type)
            result.append(payload)
        }

        if let isConnectable, isConnectable {
            appendAD(type: 0x01, payload: Data([0x06]))
        }

        if let manufacturerData, !manufacturerData.isEmpty {
            appendAD(type: 0xFF, payload: manufacturerData)
        }

        for entry in serviceData {
            let littleEndianUUID = Data(entry.uuid.reversed())
            let adType: UInt8
            switch littleEndianUUID.count {
            case 2: adType = 0x16
            case 4: adType = 0x20
            case 16: adType = 0x21
            default: continue
            }
            var payload = littleEndianUUID
            payload.append(entry.payload)
            appendAD(type: adType, payload: payload)
        }

        var uuids16 = Data()
        var uuids32 = Data()
        var uuids128 = Data()
        for uuid in serviceUUIDs {
            let littleEndian = Data(uuid.reversed())
            switch littleEndian.count {
            case 2: uuids16.append(littleEndian)
            case 4: uuids32.append(littleEndian)
            case 16: uuids128.append(littleEndian)
            default: break
            }
        }
        if !uuids16.isEmpty { appendAD(type: 0x03, payload: uuids16) }
        if !uuids32.isEmpty { appendAD(type: 0x05, payload: uuids32) }
        if !uuids128.isEmpty { appendAD(type: 0x07, payload: uuids128) }

        if let txPowerLevel {
            let clamped = Int8(clamping: txPowerLevel)
            appendAD(type: 0x0A, payload: Data([UInt8(bitPattern: clamped)]))
        }

        if let localName, !localName.isEmpty {
            let nameBytes = Data(localName.utf8)
            let remaining = maxLength - result.count
            if remaining >= 2 + nameBytes.count {
                appendAD(type: 0x09, payload: nameBytes)
            } else if remaining >= 3 {
                let truncated = Data(nameBytes.prefix(remaining - 2))
                appendAD(type: 0x08, payload: truncated)
            }
        }

        return result
    }

    static func encode(advertisementData: [String: Any]) -> Data {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let txPower = (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.intValue
        let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map(\.data) ?? []
        let serviceDataMap = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        let serviceData =
            serviceDataMap
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map { (uuid: $0.key.data, payload: $0.value) }
        let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data

        return encode(
            localName: localName,
            txPowerLevel: txPower,
            isConnectable: isConnectable,
            serviceUUIDs: serviceUUIDs,
            serviceData: serviceData,
            manufacturerData: manufacturerData
        )
    }

    static func fallbackMACAddress(for uuid: UUID) -> UInt64 {
        let digest = SHA256.hash(data: Data(uuid.uuidString.utf8))
        var bytes = Array(digest.prefix(6))
        // Locally administered (bit 1 = 1), unicast (bit 0 = 0).
        bytes[0] = (bytes[0] | 0x02) & 0xFE
        return macAddressUInt64(from: bytes)
    }

    static func macAddressUInt64(from bytes: [UInt8]) -> UInt64 {
        guard bytes.count == 6 else { return 0 }
        var value: UInt64 = 0
        for byte in bytes {
            value = (value << 8) | UInt64(byte)
        }
        return value
    }

    static func formatMACAddress(_ address: UInt64) -> String {
        let bytes: [UInt8] = [
            UInt8((address >> 40) & 0xFF),
            UInt8((address >> 32) & 0xFF),
            UInt8((address >> 24) & 0xFF),
            UInt8((address >> 16) & 0xFF),
            UInt8((address >> 8) & 0xFF),
            UInt8(address & 0xFF),
        ]
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func parseMACAddress(from data: Data) -> UInt64? {
        if data.count == 6 {
            return macAddressUInt64(from: Array(data))
        }
        if data.count == 7 {
            // CoreBluetooth private address data can include a leading or trailing type byte.
            return macAddressUInt64(from: Array(data.prefix(6)))
        }
        return nil
    }

    static func parseMACAddress(from string: String) -> UInt64? {
        let cleaned =
            string
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard cleaned.count == 12 else { return nil }
        return UInt64(cleaned, radix: 16)
    }
}

final class CoreBluetoothScanner: NSObject, BluetoothScannerBackend, CBCentralManagerDelegate, CBPeripheralDelegate,
    @unchecked Sendable
{
    private static let privateScanOptionActiveKey = "kCBScanOptionActive"
    private static let privateDeviceAddressKey = "kCBAdvDataDeviceAddress"
    private static let retrieveAddressSelector = NSSelectorFromString("retrieveAddressForPeripheral:")
    static let defaultMaxConnections: UInt32 = 3

    private final class PeripheralConnection {
        let address: UInt64
        let peripheral: CBPeripheral
        var nextHandle: UInt32 = 1
        var servicesByHandle: [UInt32: CBService] = [:]
        var characteristicsByHandle: [UInt32: CBCharacteristic] = [:]
        var descriptorsByHandle: [UInt32: CBDescriptor] = [:]
        var handleByCharacteristic: [ObjectIdentifier: UInt32] = [:]
        var handleByDescriptor: [ObjectIdentifier: UInt32] = [:]
        var pendingReadCharacteristicHandles: Set<UInt32> = []
        var pendingServiceDiscovery = false
        var pendingCharacteristicDiscoveryCount = 0
        var pendingDescriptorDiscoveryCount = 0

        init(address: UInt64, peripheral: CBPeripheral) {
            self.address = address
            self.peripheral = peripheral
        }

        func resetHandles() {
            nextHandle = 1
            servicesByHandle.removeAll()
            characteristicsByHandle.removeAll()
            descriptorsByHandle.removeAll()
            handleByCharacteristic.removeAll()
            handleByDescriptor.removeAll()
            pendingReadCharacteristicHandles.removeAll()
        }

        func allocateHandle() -> UInt32 {
            let value = nextHandle
            nextHandle += 1
            return value
        }
    }

    private struct LockedState: Sendable {
        var wantsScanning = false
        var isScanning = false
        var scannerState: ESPHomeBluetoothScannerState = .idle
        var scannerMode: ESPHomeBluetoothScannerMode = .passive
        var eventHandler: (@Sendable (BluetoothScannerEvent) -> Void)?
        var warnedAboutFallbackMAC = false
        var addressCache: [UUID: (address: UInt64, addressType: UInt8)] = [:]
    }

    private let queue = DispatchQueue(label: "app.macha.corebluetooth-scanner")
    private var manager: CBCentralManager?
    private var discoveredPeripherals: [UInt64: CBPeripheral] = [:]
    private var addressByPeripheralID: [UUID: UInt64] = [:]
    private var connections: [UInt64: PeripheralConnection] = [:]
    private let state = OSAllocatedUnfairLock(initialState: LockedState())

    var currentState: ESPHomeBluetoothScannerState {
        state.withLock { $0.scannerState }
    }

    var currentMode: ESPHomeBluetoothScannerMode {
        state.withLock { $0.scannerMode }
    }

    var supportsPassiveScan: Bool { true }
    var maxConnections: UInt32 { Self.defaultMaxConnections }

    func setEventHandler(_ handler: (@Sendable (BluetoothScannerEvent) -> Void)?) {
        state.withLock { $0.eventHandler = handler }
    }

    func startScanning() {
        queue.async { [self] in
            state.withLock { $0.wantsScanning = true }
            let central: CBCentralManager
            if let existing = manager {
                central = existing
            } else {
                let created = CBCentralManager(
                    delegate: self,
                    queue: queue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false]
                )
                manager = created
                central = created
            }
            reconcileScanning(for: central)
        }
    }

    func stopScanning() {
        queue.async { [self] in
            let (wasScanning, handler, mode) = state.withLock {
                locked -> (Bool, (@Sendable (BluetoothScannerEvent) -> Void)?, ESPHomeBluetoothScannerMode) in
                locked.wantsScanning = false
                let scanning = locked.isScanning
                locked.isScanning = false
                locked.scannerState = .idle
                return (scanning, locked.eventHandler, locked.scannerMode)
            }
            if wasScanning, let manager, manager.state == .poweredOn {
                manager.stopScan()
            }
            handler?(.stateChanged(.idle, mode))
        }
    }

    func setScanMode(_ mode: ESPHomeBluetoothScannerMode) {
        queue.async { [self] in
            let (changed, isScanning, currentState, handler) = state.withLock {
                locked -> (
                    Bool,
                    Bool,
                    ESPHomeBluetoothScannerState,
                    (@Sendable (BluetoothScannerEvent) -> Void)?
                ) in
                let changed = locked.scannerMode != mode
                locked.scannerMode = mode
                return (changed, locked.isScanning, locked.scannerState, locked.eventHandler)
            }
            if changed, isScanning, let manager, manager.state == .poweredOn {
                manager.stopScan()
                let options: [String: Any] = [
                    CBCentralManagerScanOptionAllowDuplicatesKey: true,
                    Self.privateScanOptionActiveKey: mode == .active,
                ]
                manager.scanForPeripherals(withServices: nil, options: options)
            }
            handler?(.stateChanged(currentState, mode))
        }
    }

    func requestConnectionsFree() {
        queue.async { [self] in
            emitConnectionsFree()
        }
    }

    func connect(address: UInt64) {
        queue.async { [self] in
            guard let manager, manager.state == .poweredOn else {
                emit(.connectionChanged(address: address, connected: false, mtu: 0, error: Int32(ENETDOWN)))
                return
            }
            if let existing = connections[address], existing.peripheral.state == .connected {
                let mtu = UInt32(existing.peripheral.maximumWriteValueLength(for: .withoutResponse) + 3)
                emit(.connectionChanged(address: address, connected: true, mtu: mtu, error: 0))
                return
            }
            guard connections[address] != nil || UInt32(connections.count) < maxConnections else {
                emit(.connectionChanged(address: address, connected: false, mtu: 0, error: Int32(ENOMEM)))
                return
            }
            guard let peripheral = discoveredPeripherals[address] else {
                emit(.connectionChanged(address: address, connected: false, mtu: 0, error: Int32(ENOENT)))
                return
            }
            let connection = PeripheralConnection(address: address, peripheral: peripheral)
            connections[address] = connection
            peripheral.delegate = self
            emitConnectionsFree()
            manager.connect(peripheral, options: nil)
        }
    }

    func disconnect(address: UInt64) {
        queue.async { [self] in
            guard let connection = connections[address] else {
                emit(.connectionChanged(address: address, connected: false, mtu: 0, error: 0))
                return
            }
            if let manager, manager.state == .poweredOn {
                manager.cancelPeripheralConnection(connection.peripheral)
            } else {
                connections.removeValue(forKey: address)
                emit(.connectionChanged(address: address, connected: false, mtu: 0, error: 0))
                emitConnectionsFree()
            }
        }
    }

    func disconnectAll() {
        queue.async { [self] in
            let active = Array(connections.values)
            connections.removeAll()
            if let manager, manager.state == .poweredOn {
                for connection in active {
                    manager.cancelPeripheralConnection(connection.peripheral)
                }
            }
            if !active.isEmpty {
                emitConnectionsFree()
            }
        }
    }

    func getServices(address: UInt64) {
        queue.async { [self] in
            guard let connection = connections[address], connection.peripheral.state == .connected else {
                emit(.gattError(address: address, handle: 0, error: Int32(ENOTCONN)))
                return
            }
            connection.resetHandles()
            connection.pendingServiceDiscovery = true
            connection.pendingCharacteristicDiscoveryCount = 0
            connection.pendingDescriptorDiscoveryCount = 0
            connection.peripheral.discoverServices(nil)
        }
    }

    func readCharacteristic(address: UInt64, handle: UInt32) {
        queue.async { [self] in
            guard let connection = connections[address], connection.peripheral.state == .connected else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOTCONN)))
                return
            }
            guard let characteristic = connection.characteristicsByHandle[handle] else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOENT)))
                return
            }
            connection.pendingReadCharacteristicHandles.insert(handle)
            connection.peripheral.readValue(for: characteristic)
        }
    }

    func writeCharacteristic(address: UInt64, handle: UInt32, response: Bool, data: Data) {
        queue.async { [self] in
            guard let connection = connections[address], connection.peripheral.state == .connected else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOTCONN)))
                return
            }
            guard let characteristic = connection.characteristicsByHandle[handle] else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOENT)))
                return
            }
            let writeType: CBCharacteristicWriteType = response ? .withResponse : .withoutResponse
            connection.peripheral.writeValue(data, for: characteristic, type: writeType)
            if !response {
                emit(.gattWriteResponse(address: address, handle: handle))
            }
        }
    }

    func readDescriptor(address: UInt64, handle: UInt32) {
        queue.async { [self] in
            guard let connection = connections[address], connection.peripheral.state == .connected else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOTCONN)))
                return
            }
            guard let descriptor = connection.descriptorsByHandle[handle] else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOENT)))
                return
            }
            connection.peripheral.readValue(for: descriptor)
        }
    }

    func writeDescriptor(address: UInt64, handle: UInt32, data: Data) {
        queue.async { [self] in
            guard let connection = connections[address], connection.peripheral.state == .connected else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOTCONN)))
                return
            }
            guard let descriptor = connection.descriptorsByHandle[handle] else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOENT)))
                return
            }
            connection.peripheral.writeValue(data, for: descriptor)
        }
    }

    func setNotify(address: UInt64, handle: UInt32, enable: Bool) {
        queue.async { [self] in
            guard let connection = connections[address], connection.peripheral.state == .connected else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOTCONN)))
                return
            }
            guard let characteristic = connection.characteristicsByHandle[handle] else {
                emit(.gattError(address: address, handle: handle, error: Int32(ENOENT)))
                return
            }
            connection.peripheral.setNotifyValue(enable, for: characteristic)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        reconcileScanning(for: central)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let address = addressByPeripheralID[peripheral.identifier],
            connections[address] != nil
        else {
            return
        }
        let mtu = UInt32(peripheral.maximumWriteValueLength(for: .withoutResponse) + 3)
        emit(.connectionChanged(address: address, connected: true, mtu: mtu, error: 0))
        emitConnectionsFree()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard let address = addressByPeripheralID[peripheral.identifier] else { return }
        connections.removeValue(forKey: address)
        let code = Int32((error as NSError?)?.code ?? Int(EIO))
        emit(.connectionChanged(address: address, connected: false, mtu: 0, error: code == 0 ? Int32(EIO) : code))
        emitConnectionsFree()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        guard let address = addressByPeripheralID[peripheral.identifier] else { return }
        connections.removeValue(forKey: address)
        let code = Int32((error as NSError?)?.code ?? 0)
        emit(.connectionChanged(address: address, connected: false, mtu: 0, error: code))
        emitConnectionsFree()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let address = addressByPeripheralID[peripheral.identifier],
            let connection = connections[address]
        else {
            return
        }
        if let error {
            connection.pendingServiceDiscovery = false
            emit(.gattError(address: address, handle: 0, error: Int32((error as NSError).code)))
            return
        }
        let services = peripheral.services ?? []
        if services.isEmpty {
            finishServiceDiscovery(for: connection)
            return
        }
        connection.pendingCharacteristicDiscoveryCount = services.count
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard let address = addressByPeripheralID[peripheral.identifier],
            let connection = connections[address],
            connection.pendingServiceDiscovery
        else {
            return
        }
        connection.pendingCharacteristicDiscoveryCount = max(0, connection.pendingCharacteristicDiscoveryCount - 1)
        let characteristics = error == nil ? (service.characteristics ?? []) : []
        for characteristic in characteristics {
            connection.pendingDescriptorDiscoveryCount += 1
            peripheral.discoverDescriptors(for: characteristic)
        }
        if connection.pendingCharacteristicDiscoveryCount == 0 && connection.pendingDescriptorDiscoveryCount == 0 {
            finishServiceDiscovery(for: connection)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverDescriptorsFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let address = addressByPeripheralID[peripheral.identifier],
            let connection = connections[address],
            connection.pendingServiceDiscovery
        else {
            return
        }
        connection.pendingDescriptorDiscoveryCount = max(0, connection.pendingDescriptorDiscoveryCount - 1)
        if connection.pendingCharacteristicDiscoveryCount == 0 && connection.pendingDescriptorDiscoveryCount == 0 {
            finishServiceDiscovery(for: connection)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let address = addressByPeripheralID[peripheral.identifier],
            let connection = connections[address],
            let handle = connection.handleByCharacteristic[ObjectIdentifier(characteristic)]
        else {
            return
        }
        let wasPendingRead = connection.pendingReadCharacteristicHandles.remove(handle) != nil
        if let error {
            emit(.gattError(address: address, handle: handle, error: Int32((error as NSError).code)))
            return
        }
        let value = characteristic.value ?? Data()
        if wasPendingRead {
            emit(.gattReadResponse(address: address, handle: handle, data: value))
        } else {
            emit(.gattNotifyData(address: address, handle: handle, data: value))
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let address = addressByPeripheralID[peripheral.identifier],
            let connection = connections[address],
            let handle = connection.handleByCharacteristic[ObjectIdentifier(characteristic)]
        else {
            return
        }
        if let error {
            emit(.gattError(address: address, handle: handle, error: Int32((error as NSError).code)))
            return
        }
        emit(.gattWriteResponse(address: address, handle: handle))
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let address = addressByPeripheralID[peripheral.identifier],
            let connection = connections[address],
            let handle = connection.handleByCharacteristic[ObjectIdentifier(characteristic)]
        else {
            return
        }
        if let error {
            emit(.gattError(address: address, handle: handle, error: Int32((error as NSError).code)))
            return
        }
        emit(.gattNotifyResponse(address: address, handle: handle))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        guard let address = addressByPeripheralID[peripheral.identifier],
            let connection = connections[address],
            let handle = connection.handleByDescriptor[ObjectIdentifier(descriptor)]
        else {
            return
        }
        if let error {
            emit(.gattError(address: address, handle: handle, error: Int32((error as NSError).code)))
            return
        }
        emit(.gattReadResponse(address: address, handle: handle, data: Self.encodeDescriptorValue(descriptor.value)))
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: Error?) {
        guard let address = addressByPeripheralID[peripheral.identifier],
            let connection = connections[address],
            let handle = connection.handleByDescriptor[ObjectIdentifier(descriptor)]
        else {
            return
        }
        if let error {
            emit(.gattError(address: address, handle: handle, error: Int32((error as NSError).code)))
            return
        }
        emit(.gattWriteResponse(address: address, handle: handle))
    }

    private func finishServiceDiscovery(for connection: PeripheralConnection) {
        connection.pendingServiceDiscovery = false
        var encodedServices: [ESPHomeBluetoothGATTService] = []
        for service in connection.peripheral.services ?? [] {
            let serviceHandle = connection.allocateHandle()
            connection.servicesByHandle[serviceHandle] = service
            var encodedCharacteristics: [ESPHomeBluetoothGATTCharacteristic] = []
            for characteristic in service.characteristics ?? [] {
                let charHandle = connection.allocateHandle()
                connection.characteristicsByHandle[charHandle] = characteristic
                connection.handleByCharacteristic[ObjectIdentifier(characteristic)] = charHandle
                var encodedDescriptors: [ESPHomeBluetoothGATTDescriptor] = []
                for descriptor in characteristic.descriptors ?? [] {
                    let descHandle = connection.allocateHandle()
                    connection.descriptorsByHandle[descHandle] = descriptor
                    connection.handleByDescriptor[ObjectIdentifier(descriptor)] = descHandle
                    encodedDescriptors.append(
                        ESPHomeBluetoothGATTDescriptor(
                            uuid: ESPHomeBluetoothUUID.encode128Bit(descriptor.uuid.data),
                            handle: descHandle
                        )
                    )
                }
                encodedCharacteristics.append(
                    ESPHomeBluetoothGATTCharacteristic(
                        uuid: ESPHomeBluetoothUUID.encode128Bit(characteristic.uuid.data),
                        handle: charHandle,
                        properties: UInt32(characteristic.properties.rawValue & 0xFF),
                        descriptors: encodedDescriptors
                    )
                )
            }
            encodedServices.append(
                ESPHomeBluetoothGATTService(
                    uuid: ESPHomeBluetoothUUID.encode128Bit(service.uuid.data),
                    handle: serviceHandle,
                    characteristics: encodedCharacteristics
                )
            )
        }
        if !encodedServices.isEmpty {
            emit(.gattServices(address: connection.address, services: encodedServices))
        }
        emit(.gattServicesDone(address: connection.address))
    }

    private func emit(_ event: BluetoothScannerEvent) {
        let handler = state.withLock { $0.eventHandler }
        handler?(event)
    }

    private func emitConnectionsFree() {
        let allocated = Array(connections.keys).sorted()
        let used = UInt32(min(allocated.count, Int(maxConnections)))
        emit(.connectionsFreeChanged(free: maxConnections - used, limit: maxConnections, allocated: allocated))
    }

    private static func encodeDescriptorValue(_ value: Any?) -> Data {
        if let data = value as? Data { return data }
        if let string = value as? String { return Data(string.utf8) }
        if let number = value as? NSNumber {
            var raw = number.uint16Value.littleEndian
            return withUnsafeBytes(of: &raw) { Data($0) }
        }
        return Data()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) {
        let rssiValue = rssi.int32Value
        // CoreBluetooth uses 127 to indicate RSSI is unavailable.
        guard rssiValue != 127 else { return }

        let (address, addressType) = resolveAddress(
            for: peripheral,
            central: central,
            advertisementData: advertisementData
        )
        if discoveredPeripherals.count >= 2048, discoveredPeripherals[address] == nil {
            let activeAddresses = Set(connections.keys)
            discoveredPeripherals = discoveredPeripherals.filter { activeAddresses.contains($0.key) }
        }
        discoveredPeripherals[address] = peripheral
        addressByPeripheralID[peripheral.identifier] = address
        let rawData = BLEAdvertisementEncoder.encode(advertisementData: advertisementData)
        guard !rawData.isEmpty else { return }

        let advertisement = BLEAdvertisement(
            address: address,
            addressType: addressType,
            rssi: rssiValue,
            data: rawData
        )
        let handler = state.withLock { $0.eventHandler }
        handler?(.advertisement(advertisement))
    }

    private func reconcileScanning(for central: CBCentralManager) {
        let centralState = central.state
        let (nextState, mode, handler, shouldStartScan, warning) = state.withLock {
            locked -> (
                ESPHomeBluetoothScannerState,
                ESPHomeBluetoothScannerMode,
                (@Sendable (BluetoothScannerEvent) -> Void)?,
                Bool,
                String?
            ) in
            guard locked.wantsScanning else {
                locked.isScanning = false
                locked.scannerState = .idle
                return (.idle, locked.scannerMode, locked.eventHandler, false, nil)
            }
            switch centralState {
            case .poweredOn:
                let needsStart = !locked.isScanning
                locked.isScanning = true
                locked.scannerState = .running
                return (.running, locked.scannerMode, locked.eventHandler, needsStart, nil)
            case .poweredOff:
                locked.isScanning = false
                locked.scannerState = .idle
                return (
                    .idle, locked.scannerMode, locked.eventHandler, false,
                    "macOS Bluetooth is powered off; BLE scanning is paused."
                )
            case .unauthorized:
                locked.isScanning = false
                locked.scannerState = .failed
                return (
                    .failed, locked.scannerMode, locked.eventHandler, false,
                    "macOS denied Bluetooth permission for macHA. Allow Bluetooth in System Settings > Privacy & Security > Bluetooth."
                )
            case .unsupported:
                locked.isScanning = false
                locked.scannerState = .failed
                return (
                    .failed, locked.scannerMode, locked.eventHandler, false,
                    "This Mac does not support Bluetooth Low Energy."
                )
            case .resetting, .unknown:
                locked.isScanning = false
                locked.scannerState = .starting
                return (.starting, locked.scannerMode, locked.eventHandler, false, nil)
            @unknown default:
                locked.isScanning = false
                locked.scannerState = .failed
                return (.failed, locked.scannerMode, locked.eventHandler, false, nil)
            }
        }

        if shouldStartScan {
            let options: [String: Any] = [
                CBCentralManagerScanOptionAllowDuplicatesKey: true,
                Self.privateScanOptionActiveKey: mode == .active,
            ]
            central.scanForPeripherals(withServices: nil, options: options)
        }
        if let warning {
            handler?(.warning(warning))
        }
        handler?(.stateChanged(nextState, mode))
    }

    private func resolveAddress(
        for peripheral: CBPeripheral,
        central: CBCentralManager,
        advertisementData: [String: Any]
    ) -> (UInt64, UInt8) {
        let peripheralID = peripheral.identifier
        if let cached = state.withLock({ $0.addressCache[peripheralID] }) {
            return cached
        }

        if let rawAddress = advertisementData[Self.privateDeviceAddressKey] {
            if let data = rawAddress as? Data, let parsed = BLEAdvertisementEncoder.parseMACAddress(from: data) {
                cacheAddress((parsed, 0), for: peripheralID)
                return (parsed, 0)
            }
            if let text = rawAddress as? String, let parsed = BLEAdvertisementEncoder.parseMACAddress(from: text) {
                cacheAddress((parsed, 0), for: peripheralID)
                return (parsed, 0)
            }
        }

        if central.responds(to: Self.retrieveAddressSelector),
            let unmanaged = central.perform(Self.retrieveAddressSelector, with: peripheral)
        {
            let value = unmanaged.takeUnretainedValue()
            if let data = value as? Data, let parsed = BLEAdvertisementEncoder.parseMACAddress(from: data) {
                cacheAddress((parsed, 0), for: peripheralID)
                return (parsed, 0)
            }
            if let text = value as? String, let parsed = BLEAdvertisementEncoder.parseMACAddress(from: text) {
                cacheAddress((parsed, 0), for: peripheralID)
                return (parsed, 0)
            }
        }

        let fallback = BLEAdvertisementEncoder.fallbackMACAddress(for: peripheralID)
        let shouldWarn = state.withLock { locked -> Bool in
            if locked.warnedAboutFallbackMAC { return false }
            locked.warnedAboutFallbackMAC = true
            return true
        }
        if shouldWarn {
            let handler = state.withLock { $0.eventHandler }
            handler?(
                .warning(
                    "Using synthetic BLE MAC addresses because macOS did not expose hardware peripheral addresses."))
        }
        cacheAddress((fallback, 1), for: peripheralID)
        return (fallback, 1)
    }

    private func cacheAddress(_ entry: (UInt64, UInt8), for id: UUID) {
        state.withLock { locked in
            if locked.addressCache.count >= 2048 {
                locked.addressCache.removeAll(keepingCapacity: true)
            }
            locked.addressCache[id] = entry
        }
    }
}
