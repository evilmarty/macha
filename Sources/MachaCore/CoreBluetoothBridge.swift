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
    case warning(String)
}

protocol BluetoothScannerBackend: Sendable {
    var currentState: ESPHomeBluetoothScannerState { get }
    var currentMode: ESPHomeBluetoothScannerMode { get }
    var supportsPassiveScan: Bool { get }
    func setEventHandler(_ handler: (@Sendable (BluetoothScannerEvent) -> Void)?)
    func startScanning()
    func stopScanning()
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
        let serviceData = serviceDataMap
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
            UInt8(address & 0xFF)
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
        let cleaned = string
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard cleaned.count == 12 else { return nil }
        return UInt64(cleaned, radix: 16)
    }
}

final class CoreBluetoothScanner: NSObject, BluetoothScannerBackend, CBCentralManagerDelegate, @unchecked Sendable {
    private static let privateScanOptionActiveKey = "kCBScanOptionActive"
    private static let privateDeviceAddressKey = "kCBAdvDataDeviceAddress"
    private static let retrieveAddressSelector = NSSelectorFromString("retrieveAddressForPeripheral:")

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
    private let state = OSAllocatedUnfairLock(initialState: LockedState())

    var currentState: ESPHomeBluetoothScannerState {
        state.withLock { $0.scannerState }
    }

    var currentMode: ESPHomeBluetoothScannerMode {
        state.withLock { $0.scannerMode }
    }

    var supportsPassiveScan: Bool { true }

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
            let (wasScanning, handler, mode) = state.withLock { locked -> (Bool, (@Sendable (BluetoothScannerEvent) -> Void)?, ESPHomeBluetoothScannerMode) in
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

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        reconcileScanning(for: central)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let rssiValue = RSSI.int32Value
        // CoreBluetooth uses 127 to indicate RSSI is unavailable.
        guard rssiValue != 127 else { return }

        let (address, addressType) = resolveAddress(
            for: peripheral,
            central: central,
            advertisementData: advertisementData
        )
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
        let (nextState, mode, handler, shouldStartScan, warning) = state.withLock { locked -> (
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
                return (.idle, locked.scannerMode, locked.eventHandler, false,
                        "macOS Bluetooth is powered off; BLE scanning is paused.")
            case .unauthorized:
                locked.isScanning = false
                locked.scannerState = .failed
                return (.failed, locked.scannerMode, locked.eventHandler, false,
                        "macOS denied Bluetooth permission for macHA. Allow Bluetooth in System Settings > Privacy & Security > Bluetooth.")
            case .unsupported:
                locked.isScanning = false
                locked.scannerState = .failed
                return (.failed, locked.scannerMode, locked.eventHandler, false,
                        "This Mac does not support Bluetooth Low Energy.")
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
                Self.privateScanOptionActiveKey: mode == .active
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
           let unmanaged = central.perform(Self.retrieveAddressSelector, with: peripheral) {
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
            handler?(.warning("Using synthetic BLE MAC addresses because macOS did not expose hardware peripheral addresses."))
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
