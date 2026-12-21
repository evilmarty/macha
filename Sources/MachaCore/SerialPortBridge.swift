import Containerization
import ContainerizationExtras
import Darwin
import Foundation
import Virtualization
import os

public struct SerialPortConfiguration: Codable, Equatable, Hashable, Sendable {
    public static let defaultBaudRate: UInt32 = 115_200
    public static let supportedBaudRates: [UInt32] = [
        9_600, 19_200, 38_400, 57_600, 115_200, 230_400, 460_800, 921_600,
    ]
    public static let validBaudRateRange: ClosedRange<UInt32> = 300...4_000_000

    public let devicePath: String
    public let baudRate: UInt32

    public init(devicePath: String, baudRate: UInt32 = SerialPortConfiguration.defaultBaudRate) {
        self.devicePath = devicePath
        self.baudRate = baudRate
    }

    public var deviceName: String {
        URL(fileURLWithPath: devicePath).lastPathComponent
    }

    public static func isValidDevicePath(_ path: String) -> Bool {
        guard path.hasPrefix("/dev/cu."), path.utf8.count > 8, path.utf8.count <= 256,
            !path.utf8.contains(0)
        else {
            return false
        }
        let name = path.dropFirst(5)
        guard !name.contains("/"), name != ".", name != ".." else {
            return false
        }
        return name.utf8.allSatisfy { (33...126).contains($0) }
    }

    public static func isValidBaudRate(_ rate: UInt32) -> Bool {
        validBaudRateRange.contains(rate)
    }

    public static func availableHostDeviceInfos(
        in devDirectory: URL = URL(fileURLWithPath: "/dev", isDirectory: true)
    ) -> [HostSerialDeviceInfo] {
        HostUSBSerialDevices.discover(in: devDirectory)
    }

    public static func availableHostDevices(
        in devDirectory: URL = URL(fileURLWithPath: "/dev", isDirectory: true)
    ) -> [String] {
        availableHostDeviceInfos(in: devDirectory).map(\.devicePath)
    }
}

enum SerialPortError: LocalizedError, Equatable {
    case invalidPath(String)
    case unsupportedBaudRate(UInt32)
    case deviceNotFound(String)
    case notCharacterDevice(String)
    case busy(String, owner: String?)
    case openFailed(String, Int32)
    case configurationFailed(String, Int32)
    case pipeFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidPath(let path):
            "Invalid serial device path: \(path)."
        case .unsupportedBaudRate(let rate):
            "Unsupported serial baud rate: \(rate)."
        case .deviceNotFound(let path):
            "Serial device not found: \(path)."
        case .notCharacterDevice(let path):
            "Path is not a serial character device: \(path)."
        case .busy(let path, let owner):
            if let owner {
                "Serial device \(path) is already in use by app \(owner)."
            } else {
                "Serial device \(path) is busy or already open by another process."
            }
        case .openFailed(let path, let code):
            "Failed to open serial device \(path): \(String(cString: strerror(code)))."
        case .configurationFailed(let path, let code):
            "Failed to configure serial device \(path): \(String(cString: strerror(code)))."
        case .pipeFailed(let code):
            "Failed to create serial bridge pipes: \(String(cString: strerror(code)))."
        }
    }
}

actor SerialPortRegistry {
    private var claims: [String: String] = [:]

    func claim(_ paths: [String], for slug: String) throws {
        var unique: [String] = []
        var seen: Set<String> = []
        for path in paths where seen.insert(path).inserted {
            unique.append(path)
        }
        for path in unique {
            if let owner = claims[path], owner != slug {
                throw SerialPortError.busy(path, owner: owner)
            }
        }
        for path in unique {
            claims[path] = slug
        }
    }

    func claimAvailable(_ paths: [String], for slug: String) -> (
        claimed: [String], skipped: [(path: String, owner: String)]
    ) {
        var claimed: [String] = []
        var skipped: [(path: String, owner: String)] = []
        var seen: Set<String> = []
        for path in paths where seen.insert(path).inserted {
            if let owner = claims[path], owner != slug {
                skipped.append((path: path, owner: owner))
            } else {
                claims[path] = slug
                claimed.append(path)
            }
        }
        return (claimed, skipped)
    }

    func release(_ paths: [String], for slug: String) {
        for path in paths where claims[path] == slug {
            claims.removeValue(forKey: path)
        }
    }

    func releaseAll(for slug: String) {
        claims = claims.filter { $0.value != slug }
    }

    func owner(of path: String) -> String? {
        claims[path]
    }
}

enum SerialPortDeviceSelection {
    static func isValidByIDPath(_ path: String) -> Bool {
        let prefix = "/dev/serial/by-id/"
        guard path.hasPrefix(prefix), path.utf8.count <= 255 else { return false }
        let name = String(path.dropFirst(prefix.count))
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return false }
        return !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func extractRequestedDevicePaths(from optionsData: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: optionsData) else {
            return []
        }
        var found: Set<String> = []
        collectPaths(from: root, into: &found)
        return found.sorted()
    }

    static func resolveRequestedDevicePaths(
        from optionsData: Data,
        hostDevices: [HostSerialDeviceInfo]
    ) -> [String] {
        let requested = extractRequestedDevicePaths(from: optionsData)
        guard !requested.isEmpty else { return [] }
        var byIDToPath: [String: String] = [:]
        for info in hostDevices {
            if let byID = info.byID {
                byIDToPath[byID] = info.devicePath
            }
        }
        var resolved: Set<String> = []
        for path in requested {
            if let mapped = byIDToPath[path] {
                resolved.insert(mapped)
            } else if SerialPortConfiguration.isValidDevicePath(path) {
                resolved.insert(path)
            }
        }
        return resolved.sorted()
    }

    private static func collectPaths(from value: Any, into found: inout Set<String>) {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if SerialPortConfiguration.isValidDevicePath(trimmed) || isValidByIDPath(trimmed) {
                found.insert(trimmed)
            }
        } else if let dictionary = value as? [String: Any] {
            for entry in dictionary.values {
                collectPaths(from: entry, into: &found)
            }
        } else if let array = value as? [Any] {
            for item in array {
                collectPaths(from: item, into: &found)
            }
        }
    }
}

final class SerialPortBridge: @unchecked Sendable {
    private static let tiocExcl: UInt = 0x2000_740d
    private static let iossIOSpeed: UInt = 0x8008_5402
    private static let maxPendingBytes = 64 * 1024

    private final class DeviceFDTracker {
        private let fd: Int32
        private var remaining = 2
        private var closed = false

        init(fd: Int32) {
            self.fd = fd
        }

        func release() {
            remaining -= 1
            if remaining == 0, !closed {
                closed = true
                Darwin.close(fd)
            }
        }
    }

    let devicePath: String
    let baudRate: UInt32
    let guestReadHandle: FileHandle
    let guestWriteHandle: FileHandle

    private let queue: DispatchQueue
    private let validateDevicePath: Bool
    private let exclusive: Bool
    private var deviceFD: Int32
    private let hostToGuestWriteFD: Int32
    private let guestToHostReadFD: Int32
    private let onDisconnect: (@Sendable (String, String) -> Void)?
    private let onReconnect: (@Sendable (String) -> Void)?

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private struct State {
        var closed = false
        var disconnected = false
    }

    private var deviceReadSource: DispatchSourceRead?
    private var deviceWriteSource: DispatchSourceWrite?
    private var guestReadSource: DispatchSourceRead?
    private var hostToGuestWriteSource: DispatchSourceWrite?
    private var reconnectMonitor: HostUSBSerialMonitor?

    private var deviceWriteSuspended = true
    private var hostToGuestWriteSuspended = true
    private var pendingToDevice = Data()
    private var pendingToGuest = Data()

    init(
        devicePath: String,
        baudRate: UInt32 = SerialPortConfiguration.defaultBaudRate,
        validateDevicePath: Bool = true,
        exclusive: Bool = true,
        onDisconnect: (@Sendable (String, String) -> Void)? = nil,
        onReconnect: (@Sendable (String) -> Void)? = nil
    ) throws {
        if validateDevicePath {
            guard SerialPortConfiguration.isValidDevicePath(devicePath) else {
                throw SerialPortError.invalidPath(devicePath)
            }
        }
        guard SerialPortConfiguration.isValidBaudRate(baudRate) else {
            throw SerialPortError.unsupportedBaudRate(baudRate)
        }

        let fd = try Self.openDevice(
            path: devicePath,
            baudRate: baudRate,
            validateDevicePath: validateDevicePath,
            exclusive: exclusive
        )

        do {
            var hostToGuest: [Int32] = [-1, -1]
            guard pipe(&hostToGuest) == 0 else {
                throw SerialPortError.pipeFailed(errno)
            }
            var guestToHost: [Int32] = [-1, -1]
            guard pipe(&guestToHost) == 0 else {
                let code = errno
                Darwin.close(hostToGuest[0])
                Darwin.close(hostToGuest[1])
                throw SerialPortError.pipeFailed(code)
            }

            do {
                try Self.configurePipeFD(hostToGuest[0], nonBlocking: false)
                try Self.configurePipeFD(hostToGuest[1], nonBlocking: true)
                try Self.configurePipeFD(guestToHost[0], nonBlocking: true)
                try Self.configurePipeFD(guestToHost[1], nonBlocking: false)
            } catch {
                Darwin.close(hostToGuest[0])
                Darwin.close(hostToGuest[1])
                Darwin.close(guestToHost[0])
                Darwin.close(guestToHost[1])
                throw error
            }

            self.devicePath = devicePath
            self.baudRate = baudRate
            self.validateDevicePath = validateDevicePath
            self.exclusive = exclusive
            self.deviceFD = fd
            self.hostToGuestWriteFD = hostToGuest[1]
            self.guestToHostReadFD = guestToHost[0]
            self.guestReadHandle = FileHandle(fileDescriptor: hostToGuest[0], closeOnDealloc: true)
            self.guestWriteHandle = FileHandle(fileDescriptor: guestToHost[1], closeOnDealloc: true)
            self.onDisconnect = onDisconnect
            self.onReconnect = onReconnect
            self.queue = DispatchQueue(
                label: "app.macha.serial-bridge.\(URL(fileURLWithPath: devicePath).lastPathComponent)")
            self.startPumping()
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func openDevice(
        path: String,
        baudRate: UInt32,
        validateDevicePath: Bool,
        exclusive: Bool
    ) throws -> Int32 {
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { throw SerialPortError.deviceNotFound(path) }
            if code == EBUSY { throw SerialPortError.busy(path, owner: nil) }
            throw SerialPortError.openFailed(path, code)
        }

        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                throw SerialPortError.openFailed(path, errno)
            }
            guard (info.st_mode & S_IFMT) == S_IFCHR else {
                throw SerialPortError.notCharacterDevice(path)
            }

            if exclusive {
                if ioctl(fd, Self.tiocExcl) != 0 {
                    let code = errno
                    if code == EBUSY {
                        throw SerialPortError.busy(path, owner: nil)
                    }
                    if validateDevicePath || (code != ENOTTY && code != EINVAL) {
                        throw SerialPortError.configurationFailed(path, code)
                    }
                }
            }

            try Self.configureTermios(fd: fd, devicePath: path, baudRate: baudRate)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    deinit {
        close()
    }

    func close() {
        let shouldClose = lock.withLock { state -> Bool in
            guard !state.closed else { return false }
            state.closed = true
            return true
        }
        guard shouldClose else { return }
        queue.async { [self] in
            self.teardownAllOnQueue()
        }
    }

    @discardableResult
    func attemptReconnect(to overridePath: String? = nil) -> Bool {
        queue.sync {
            attemptReconnectOnQueue(to: overridePath ?? devicePath)
        }
    }

    private func startPumping() {
        let guestRead = DispatchSource.makeReadSource(fileDescriptor: guestToHostReadFD, queue: queue)
        let toGuestWrite = DispatchSource.makeWriteSource(fileDescriptor: hostToGuestWriteFD, queue: queue)

        guestRead.setEventHandler { [weak self] in self?.handleGuestReadable() }
        let g2hFD = guestToHostReadFD
        guestRead.setCancelHandler { Darwin.close(g2hFD) }

        toGuestWrite.setEventHandler { [weak self] in self?.flushPendingToGuest() }
        let h2gFD = hostToGuestWriteFD
        toGuestWrite.setCancelHandler { Darwin.close(h2gFD) }

        guestReadSource = guestRead
        hostToGuestWriteSource = toGuestWrite

        attachDeviceSourcesOnQueue(fd: deviceFD)
        guestRead.resume()
    }

    private func attachDeviceSourcesOnQueue(fd: Int32) {
        let tracker = DeviceFDTracker(fd: fd)
        let devRead = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let devWrite = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)

        devRead.setEventHandler { [weak self] in self?.handleDeviceReadable() }
        devRead.setCancelHandler { tracker.release() }

        devWrite.setEventHandler { [weak self] in self?.flushPendingToDevice() }
        devWrite.setCancelHandler { tracker.release() }

        deviceReadSource = devRead
        deviceWriteSource = devWrite
        deviceWriteSuspended = true
        devRead.resume()
    }

    private func handleDeviceReadable() {
        guard deviceFD >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(deviceFD, &buffer, buffer.count)
            if count > 0 {
                enqueueToGuest(Data(buffer[0..<count]))
            } else if count == 0 {
                handleDeviceDisconnect("device disconnected (EOF)")
                return
            } else {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK { return }
                handleDeviceDisconnect(String(cString: strerror(code)))
                return
            }
        }
    }

    private func handleGuestReadable() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(guestToHostReadFD, &buffer, buffer.count)
            if count > 0 {
                enqueueToDevice(Data(buffer[0..<count]))
            } else if count == 0 {
                teardownAllOnQueue()
                return
            } else {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK { return }
                teardownAllOnQueue()
                return
            }
        }
    }

    private func enqueueToGuest(_ data: Data) {
        if pendingToGuest.count + data.count > Self.maxPendingBytes {
            let overflow = pendingToGuest.count + data.count - Self.maxPendingBytes
            pendingToGuest.removeFirst(min(overflow, pendingToGuest.count))
        }
        pendingToGuest.append(data)
        flushPendingToGuest()
    }

    private func enqueueToDevice(_ data: Data) {
        guard deviceFD >= 0 else { return }
        if pendingToDevice.count + data.count > Self.maxPendingBytes {
            let overflow = pendingToDevice.count + data.count - Self.maxPendingBytes
            pendingToDevice.removeFirst(min(overflow, pendingToDevice.count))
        }
        pendingToDevice.append(data)
        flushPendingToDevice()
    }

    private func flushPendingToGuest() {
        while !pendingToGuest.isEmpty {
            let written = pendingToGuest.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(hostToGuestWriteFD, base, raw.count)
            }
            if written > 0 {
                pendingToGuest.removeFirst(written)
            } else {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK {
                    if hostToGuestWriteSuspended {
                        hostToGuestWriteSuspended = false
                        hostToGuestWriteSource?.resume()
                    }
                    return
                }
                teardownAllOnQueue()
                return
            }
        }
        if !hostToGuestWriteSuspended {
            hostToGuestWriteSuspended = true
            hostToGuestWriteSource?.suspend()
        }
    }

    private func flushPendingToDevice() {
        guard deviceFD >= 0 else { return }
        while !pendingToDevice.isEmpty {
            let written = pendingToDevice.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(deviceFD, base, raw.count)
            }
            if written > 0 {
                pendingToDevice.removeFirst(written)
            } else {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK {
                    if deviceWriteSuspended {
                        deviceWriteSuspended = false
                        deviceWriteSource?.resume()
                    }
                    return
                }
                handleDeviceDisconnect(String(cString: strerror(code)))
                return
            }
        }
        if !deviceWriteSuspended {
            deviceWriteSuspended = true
            deviceWriteSource?.suspend()
        }
    }

    private func handleDeviceDisconnect(_ reason: String) {
        let notify = lock.withLock { state -> Bool in
            guard !state.disconnected, !state.closed else { return false }
            state.disconnected = true
            return true
        }
        teardownDeviceOnQueue()
        if notify {
            onDisconnect?(devicePath, reason)
            if validateDevicePath, reconnectMonitor == nil {
                reconnectMonitor = HostUSBSerialMonitor { [weak self] in
                    guard let self else { return }
                    self.queue.async {
                        _ = self.attemptReconnectOnQueue(to: self.devicePath)
                    }
                }
            }
        }
    }

    @discardableResult
    private func attemptReconnectOnQueue(to targetPath: String) -> Bool {
        let canReconnect = lock.withLock { state -> Bool in
            !state.closed && state.disconnected
        }
        guard canReconnect else { return false }
        guard
            let newFD = try? Self.openDevice(
                path: targetPath,
                baudRate: baudRate,
                validateDevicePath: validateDevicePath,
                exclusive: exclusive
            )
        else {
            return false
        }

        let monitor = reconnectMonitor
        reconnectMonitor = nil
        if let monitor {
            DispatchQueue.global(qos: .utility).async {
                monitor.stop()
            }
        }

        // Discard any guest bytes still queued in the pipe from while disconnected.
        var discard = [UInt8](repeating: 0, count: 4096)
        while Darwin.read(guestToHostReadFD, &discard, discard.count) > 0 {}
        pendingToDevice.removeAll(keepingCapacity: false)

        deviceFD = newFD
        attachDeviceSourcesOnQueue(fd: newFD)
        lock.withLock { state in
            state.disconnected = false
        }
        onReconnect?(devicePath)
        return true
    }

    private func teardownDeviceOnQueue() {
        pendingToDevice.removeAll(keepingCapacity: false)
        deviceFD = -1

        if let source = deviceWriteSource {
            if deviceWriteSuspended {
                deviceWriteSuspended = false
                source.resume()
            }
            source.cancel()
            deviceWriteSource = nil
        }
        if let source = deviceReadSource {
            source.cancel()
            deviceReadSource = nil
        }
    }

    private func teardownAllOnQueue() {
        let monitor = reconnectMonitor
        reconnectMonitor = nil
        if let monitor {
            DispatchQueue.global(qos: .utility).async {
                monitor.stop()
            }
        }

        teardownDeviceOnQueue()
        pendingToGuest.removeAll(keepingCapacity: false)

        if let source = hostToGuestWriteSource {
            if hostToGuestWriteSuspended {
                hostToGuestWriteSuspended = false
                source.resume()
            }
            source.cancel()
            hostToGuestWriteSource = nil
        }
        if let source = guestReadSource {
            source.cancel()
            guestReadSource = nil
        }
    }

    private static func configurePipeFD(_ fd: Int32, nonBlocking: Bool) throws {
        var flags = fcntl(fd, F_GETFD)
        guard flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else {
            throw SerialPortError.pipeFailed(errno)
        }
        if nonBlocking {
            flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw SerialPortError.pipeFailed(errno)
            }
        }
    }

    private static func configureTermios(fd: Int32, devicePath: String, baudRate: UInt32) throws {
        var tty = termios()
        guard tcgetattr(fd, &tty) == 0 else {
            throw SerialPortError.configurationFailed(devicePath, errno)
        }
        cfmakeraw(&tty)
        tty.c_cflag &= ~tcflag_t(PARENB | CSTOPB | CSIZE | CRTSCTS)
        tty.c_cflag |= tcflag_t(CS8 | CREAD | CLOCAL)
        // With O_NONBLOCK, VMIN = 1 ensures empty reads return -1/EAGAIN rather than 0,
        // so 0 reliably signals EOF/hangup on disconnect.
        tty.c_cc.16 = 1  // VMIN
        tty.c_cc.17 = 0  // VTIME

        var speed = speed_t(baudRate)
        let usedStandardSpeed = cfsetspeed(&tty, speed) == 0
        guard tcsetattr(fd, TCSANOW, &tty) == 0 else {
            throw SerialPortError.configurationFailed(devicePath, errno)
        }
        if !usedStandardSpeed {
            guard ioctl(fd, Self.iossIOSpeed, &speed) == 0 else {
                throw SerialPortError.configurationFailed(devicePath, errno)
            }
        }
        _ = tcflush(fd, TCIOFLUSH)
    }
}

struct SerialPortVZExtension: VZInstanceExtension {
    let bridges: [SerialPortBridge]

    func configureVZ(
        _ config: inout VZVirtualMachineConfiguration,
        allocator: any AddressAllocator<Character>,
        storageDeviceCount: Int,
        mountsByID: [String: [Mount]]
    ) throws {
        for bridge in bridges {
            let port = VZVirtioConsoleDeviceSerialPortConfiguration()
            port.attachment = VZFileHandleSerialPortAttachment(
                fileHandleForReading: bridge.guestReadHandle,
                fileHandleForWriting: bridge.guestWriteHandle
            )
            config.serialPorts.append(port)
        }
    }

    func willStop(_ instance: VZVirtualMachineInstance) async throws {
        for bridge in bridges {
            bridge.close()
        }
    }
}

struct SerialPortVirtualMachineManager: VirtualMachineManager {
    private let base: VZVirtualMachineManager
    private let bridges: [SerialPortBridge]

    init(base: VZVirtualMachineManager, bridges: [SerialPortBridge]) {
        self.base = base
        self.bridges = bridges
    }

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var vmConfig = config.configuration
        if !bridges.isEmpty {
            vmConfig.extensions.append(SerialPortVZExtension(bridges: bridges))
        }
        return try base.create(config: StandardVMConfig(configuration: vmConfig))
    }
}
