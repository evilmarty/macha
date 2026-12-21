import CoreFoundation
import Foundation
import IOKit
import IOKit.serial
import IOKit.usb
import os

public struct HostSerialDeviceInfo: Equatable, Hashable, Sendable {
    public let devicePath: String
    public let name: String
    public let vendorID: UInt16?
    public let productID: UInt16?
    public let vendorName: String?
    public let productName: String?
    public let serialNumber: String?
    public let interfaceNumber: UInt8?
    public let locationID: UInt32?

    public init(
        devicePath: String,
        name: String? = nil,
        vendorID: UInt16? = nil,
        productID: UInt16? = nil,
        vendorName: String? = nil,
        productName: String? = nil,
        serialNumber: String? = nil,
        interfaceNumber: UInt8? = nil,
        locationID: UInt32? = nil
    ) {
        self.devicePath = devicePath
        self.name = name ?? URL(fileURLWithPath: devicePath).lastPathComponent
        self.vendorID = vendorID
        self.productID = productID
        self.vendorName = Self.cleanedMetadata(vendorName)
        self.productName = Self.cleanedMetadata(productName)
        self.serialNumber = Self.cleanedMetadata(serialNumber)
        self.interfaceNumber = interfaceNumber
        self.locationID = locationID
    }

    public var isUSB: Bool {
        vendorID != nil || productID != nil
    }

    public var vendorIDHex: String? {
        vendorID.map { String(format: "%04x", $0) }
    }

    public var productIDHex: String? {
        productID.map { String(format: "%04x", $0) }
    }

    public var interfaceNumberHex: String? {
        guard isUSB else { return nil }
        return String(format: "%02x", interfaceNumber ?? 0)
    }

    public var usbSerialIdentifier: String? {
        guard isUSB else { return nil }
        var parts: [String] = []
        if let vendor = vendorName.flatMap(Self.sanitizeByIDToken) {
            parts.append(vendor)
        } else if let vendorHex = vendorIDHex {
            parts.append(vendorHex)
        }
        if let product = productName.flatMap(Self.sanitizeByIDToken) {
            parts.append(product)
        } else if let productHex = productIDHex {
            parts.append(productHex)
        }
        if let serial = serialNumber.flatMap(Self.sanitizeByIDToken) {
            parts.append(serial)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "_")
    }

    public var byID: String? {
        guard let serialID = usbSerialIdentifier,
            let interfaceHex = interfaceNumberHex
        else {
            return nil
        }
        return "/dev/serial/by-id/usb-\(serialID)-if\(interfaceHex)"
    }

    public var displayName: String? {
        guard isUSB else { return nil }
        if let product = productName {
            if let vendor = vendorName,
                !product.lowercased().hasPrefix(vendor.lowercased())
            {
                return "\(vendor) \(product)"
            }
            return product
        }
        if let vendor = vendorName {
            if let vid = vendorIDHex, let pid = productIDHex {
                return "\(vendor) (\(vid):\(pid))"
            }
            return vendor
        }
        if let vid = vendorIDHex, let pid = productIDHex {
            return "USB Serial (\(vid):\(pid))"
        }
        return nil
    }

    public var udevAttributes: [String: String] {
        var attributes: [String: String] = [
            "DEVNAME": devicePath,
            "SUBSYSTEM": "tty",
        ]
        if isUSB {
            attributes["ID_BUS"] = "usb"
            if let vendorHex = vendorIDHex {
                attributes["ID_VENDOR_ID"] = vendorHex
            }
            if let productHex = productIDHex {
                attributes["ID_MODEL_ID"] = productHex
            }
            if let vendor = vendorName {
                attributes["ID_VENDOR"] = vendor
                attributes["ID_VENDOR_FROM_DATABASE"] = vendor
            }
            if let product = productName {
                attributes["ID_MODEL"] = product
                attributes["ID_MODEL_FROM_DATABASE"] = product
            }
            if let serial = serialNumber {
                attributes["ID_SERIAL_SHORT"] = serial
            }
            if let serialID = usbSerialIdentifier {
                attributes["ID_SERIAL"] = serialID
            }
            if let interfaceHex = interfaceNumberHex {
                attributes["ID_USB_INTERFACE_NUM"] = interfaceHex
            }
        }
        if let byID {
            attributes["DEVLINKS"] = byID
        }
        return attributes
    }

    private static func cleanedMetadata(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    static func sanitizeByIDToken(_ raw: String) -> String? {
        var result = ""
        var lastWasUnderscore = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let isAllowed =
                (48...57).contains(v)
                || (65...90).contains(v)
                || (97...122).contains(v)
                || v == 45  // -
                || v == 46  // .
                || v == 43  // +
            if isAllowed {
                result.unicodeScalars.append(scalar)
                lastWasUnderscore = false
            } else if !lastWasUnderscore {
                result.append("_")
                lastWasUnderscore = true
            }
        }
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum HostUSBSerialDevices {
    static func discover(
        in devDirectory: URL = URL(fileURLWithPath: "/dev", isDirectory: true)
    ) -> [HostSerialDeviceInfo] {
        var byPath: [String: HostSerialDeviceInfo] = [:]

        if devDirectory.standardizedFileURL.path == "/dev" {
            for info in discoverViaIOKit() {
                byPath[info.devicePath] = info
            }
        }

        if let entries = try? FileManager.default.contentsOfDirectory(atPath: devDirectory.path) {
            for entry in entries where entry.hasPrefix("cu.") {
                let path = devDirectory.appendingPathComponent(entry).path
                if byPath[path] == nil {
                    byPath[path] = HostSerialDeviceInfo(devicePath: path, name: entry)
                }
            }
        }

        return byPath.values.sorted { $0.devicePath < $1.devicePath }
    }

    private static func discoverViaIOKit() -> [HostSerialDeviceInfo] {
        guard let matching = IOServiceMatching(kIOSerialBSDServiceValue) else {
            return []
        }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var results: [HostSerialDeviceInfo] = []
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            guard let calloutPath = stringProperty(kIOCalloutDeviceKey, on: service),
                SerialPortConfiguration.isValidDevicePath(calloutPath)
            else {
                continue
            }

            let usb = resolveUSBMetadata(startingAt: service)
            results.append(
                HostSerialDeviceInfo(
                    devicePath: calloutPath,
                    vendorID: usb.vendorID,
                    productID: usb.productID,
                    vendorName: usb.vendorName,
                    productName: usb.productName,
                    serialNumber: usb.serialNumber,
                    interfaceNumber: usb.interfaceNumber,
                    locationID: usb.locationID
                ))
        }
        return results
    }

    private struct USBMetadata {
        var vendorID: UInt16?
        var productID: UInt16?
        var vendorName: String?
        var productName: String?
        var serialNumber: String?
        var interfaceNumber: UInt8?
        var locationID: UInt32?
    }

    private static func resolveUSBMetadata(startingAt service: io_object_t) -> USBMetadata {
        var metadata = USBMetadata()
        var current: io_object_t = service
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<16 {
            if metadata.interfaceNumber == nil,
                let iface = integerProperty("bInterfaceNumber", on: current),
                let value = UInt8(exactly: iface)
            {
                metadata.interfaceNumber = value
            }
            if metadata.vendorID == nil,
                let vid = integerProperty(kUSBVendorID, on: current),
                let value = UInt16(exactly: vid)
            {
                metadata.vendorID = value
            }
            if metadata.productID == nil,
                let pid = integerProperty(kUSBProductID, on: current),
                let value = UInt16(exactly: pid)
            {
                metadata.productID = value
            }
            if metadata.vendorName == nil {
                metadata.vendorName =
                    stringProperty("USB Vendor Name", on: current)
                    ?? stringProperty(kUSBVendorString, on: current)
            }
            if metadata.productName == nil {
                metadata.productName =
                    stringProperty("USB Product Name", on: current)
                    ?? stringProperty(kUSBProductString, on: current)
            }
            if metadata.serialNumber == nil {
                metadata.serialNumber =
                    stringProperty("USB Serial Number", on: current)
                    ?? stringProperty(kUSBSerialNumberString, on: current)
            }
            if metadata.locationID == nil,
                let loc = integerProperty("locationID", on: current),
                let value = UInt32(exactly: loc)
            {
                metadata.locationID = value
            }

            if metadata.vendorID != nil && metadata.productID != nil {
                break
            }

            var parent: io_registry_entry_t = 0
            let status = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            if status != KERN_SUCCESS || parent == 0 {
                break
            }
            IOObjectRelease(current)
            current = parent
        }
        return metadata
    }

    private static func stringProperty(_ key: String, on entry: io_registry_entry_t) -> String? {
        guard
            let value = IORegistryEntryCreateCFProperty(
                entry, key as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue()
        else {
            return nil
        }
        return value as? String
    }

    private static func integerProperty(_ key: String, on entry: io_registry_entry_t) -> Int64? {
        guard
            let value = IORegistryEntryCreateCFProperty(
                entry, key as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue()
        else {
            return nil
        }
        if let number = value as? NSNumber {
            return number.int64Value
        }
        return nil
    }
}

public final class HostUSBSerialMonitor: @unchecked Sendable {
    private let queue: DispatchQueue
    private let onChange: @Sendable () -> Void
    private let debounceInterval: TimeInterval
    private let lock = OSAllocatedUnfairLock(initialState: false)
    private var notificationPort: IONotificationPortRef?
    private var addedIterator: io_iterator_t = 0
    private var removedIterator: io_iterator_t = 0
    private var pendingWorkItem: DispatchWorkItem?

    public init?(
        debounceInterval: TimeInterval = 0.25,
        onChange: @escaping @Sendable () -> Void
    ) {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            return nil
        }
        let queue = DispatchQueue(label: "app.macha.usb-serial-monitor")
        self.queue = queue
        self.onChange = onChange
        self.debounceInterval = debounceInterval
        self.notificationPort = port

        IONotificationPortSetDispatchQueue(port, queue)

        let refCon = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { refCon, iterator in
            guard let refCon else { return }
            let monitor = Unmanaged<HostUSBSerialMonitor>.fromOpaque(refCon).takeUnretainedValue()
            monitor.handleNotification(iterator)
        }

        guard let addedMatching = IOServiceMatching(kIOSerialBSDServiceValue),
            IOServiceAddMatchingNotification(
                port,
                kIOFirstMatchNotification,
                addedMatching,
                callback,
                refCon,
                &addedIterator
            ) == KERN_SUCCESS
        else {
            IONotificationPortDestroy(port)
            self.notificationPort = nil
            return nil
        }

        guard let removedMatching = IOServiceMatching(kIOSerialBSDServiceValue),
            IOServiceAddMatchingNotification(
                port,
                kIOTerminatedNotification,
                removedMatching,
                callback,
                refCon,
                &removedIterator
            ) == KERN_SUCCESS
        else {
            IOObjectRelease(addedIterator)
            addedIterator = 0
            IONotificationPortDestroy(port)
            self.notificationPort = nil
            return nil
        }

        Self.drain(addedIterator)
        Self.drain(removedIterator)
    }

    deinit {
        stop()
    }

    public func stop() {
        let shouldStop = lock.withLock { stopped -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldStop else { return }
        queue.sync {
            pendingWorkItem?.cancel()
            pendingWorkItem = nil
            if addedIterator != 0 {
                IOObjectRelease(addedIterator)
                addedIterator = 0
            }
            if removedIterator != 0 {
                IOObjectRelease(removedIterator)
                removedIterator = 0
            }
            if let port = notificationPort {
                IONotificationPortDestroy(port)
                notificationPort = nil
            }
        }
    }

    private func handleNotification(_ iterator: io_iterator_t) {
        let count = Self.drain(iterator)
        guard count > 0 else { return }
        guard !lock.withLock({ $0 }) else { return }

        pendingWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, !self.lock.withLock({ $0 }) else { return }
            self.onChange()
        }
        pendingWorkItem = workItem
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: workItem)
    }

    @discardableResult
    private static func drain(_ iterator: io_iterator_t) -> Int {
        var count = 0
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            IOObjectRelease(service)
            count += 1
        }
        return count
    }
}
