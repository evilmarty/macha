import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import os

public struct BluetoothProxyStatus: Equatable, Sendable {
    public var isRunning: Bool
    public var scannerState: ESPHomeBluetoothScannerState
    public var scannerMode: ESPHomeBluetoothScannerMode
    public var connectedClients: Int
    public var activeGATTConnections: Int
    public var maxGATTConnections: Int
    public var lastWarning: String?

    public static let stopped = BluetoothProxyStatus(
        isRunning: false,
        scannerState: .idle,
        scannerMode: .passive,
        connectedClients: 0,
        activeGATTConnections: 0,
        maxGATTConnections: 3,
        lastWarning: nil
    )

    public init(
        isRunning: Bool,
        scannerState: ESPHomeBluetoothScannerState,
        scannerMode: ESPHomeBluetoothScannerMode,
        connectedClients: Int,
        activeGATTConnections: Int,
        maxGATTConnections: Int,
        lastWarning: String? = nil
    ) {
        self.isRunning = isRunning
        self.scannerState = scannerState
        self.scannerMode = scannerMode
        self.connectedClients = connectedClients
        self.activeGATTConnections = activeGATTConnections
        self.maxGATTConnections = maxGATTConnections
        self.lastWarning = lastWarning
    }

    public var summaryText: String {
        guard isRunning else {
            if let lastWarning, !lastWarning.isEmpty {
                return "Error: \(lastWarning)"
            }
            return "Waiting for Core to start…"
        }
        if scannerState == .failed {
            if let lastWarning, !lastWarning.isEmpty {
                return lastWarning
            }
            return "Bluetooth unavailable"
        }
        if connectedClients == 0 {
            if let lastWarning, !lastWarning.isEmpty {
                return lastWarning
            }
            return "Listening — waiting for Home Assistant…"
        }
        let modeText = scannerMode == .active ? "Active scan" : "Passive scan"
        let gattText = "\(activeGATTConnections)/\(maxGATTConnections) GATT"
        if scannerState == .idle, let lastWarning, !lastWarning.isEmpty {
            return "Connected · \(lastWarning)"
        }
        return "Connected · \(modeText) · \(gattText)"
    }
}

final class BluetoothProxyService: @unchecked Sendable {
    static let defaultPort: UInt16 = 6053
    static let batchFlushIntervalNanoseconds: UInt64 = 150_000_000
    static let maxBatchSize = 16
    static let keepaliveIntervalNanoseconds: UInt64 = 20_000_000_000
    static let idleTimeoutSeconds: TimeInterval = 60

    private final class ClientConnection: @unchecked Sendable {
        let id = UUID()
        let channel: Channel
        var session: ESPHomeSessionStateMachine
        var lastActivity: TimeInterval

        init(channel: Channel, identity: ESPHomeProxyIdentity, now: TimeInterval) {
            self.channel = channel
            self.session = ESPHomeSessionStateMachine(identity: identity)
            self.lastActivity = now
        }
    }

    private final class ClientHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private let service: BluetoothProxyService
        private let allowedPeerIP: String?
        private let connectionID = UUID()
        private var decoder = ESPHomeFrameDecoder()

        init(service: BluetoothProxyService, allowedPeerIP: String?) {
            self.service = service
            self.allowedPeerIP = allowedPeerIP
        }

        func channelActive(context: ChannelHandlerContext) {
            if let allowedPeerIP, context.remoteAddress?.ipAddress != allowedPeerIP {
                context.close(promise: nil)
                return
            }
            service.registerClient(id: connectionID, channel: context.channel)
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            guard let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty else { return }
            decoder.append(Data(bytes))
            do {
                while let frame = try decoder.nextFrame() {
                    service.handleFrame(frame, from: connectionID, channel: context.channel)
                }
            } catch {
                context.close(promise: nil)
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            service.unregisterClient(id: connectionID)
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            context.close(promise: nil)
        }
    }

    private struct LockedState {
        var group: MultiThreadedEventLoopGroup?
        var serverChannel: Channel?
        var boundPort: UInt16?
        var clients: [UUID: ClientConnection] = [:]
        var pendingAdvertisements: [BLEAdvertisement] = []
        var flushTask: Task<Void, Never>?
        var keepaliveTask: Task<Void, Never>?
        var stopped = false
        var scannerState: ESPHomeBluetoothScannerState = .idle
        var scannerMode: ESPHomeBluetoothScannerMode = .passive
        var activeGATTConnections = 0
        var maxGATTConnections = 3
        var lastWarning: String?
        var lastEmittedStatus: BluetoothProxyStatus?
    }

    let bindHost: String
    let preferredPort: UInt16
    let allowedPeerIP: String?
    let identity: ESPHomeProxyIdentity
    private let scanner: any BluetoothScannerBackend
    private let onWarning: (@Sendable (String) -> Void)?
    private let onStatusChange: (@Sendable (BluetoothProxyStatus) -> Void)?
    private let state = OSAllocatedUnfairLock(initialState: LockedState())

    init(
        bindHost: String,
        preferredPort: UInt16 = BluetoothProxyService.defaultPort,
        allowedPeerIP: String?,
        identity: ESPHomeProxyIdentity,
        scanner: any BluetoothScannerBackend = CoreBluetoothScanner(),
        onWarning: (@Sendable (String) -> Void)? = nil,
        onStatusChange: (@Sendable (BluetoothProxyStatus) -> Void)? = nil
    ) {
        self.bindHost = bindHost
        self.preferredPort = preferredPort
        self.allowedPeerIP = allowedPeerIP
        self.identity = identity
        self.scanner = scanner
        self.onWarning = onWarning
        self.onStatusChange = onStatusChange
        let initialState = scanner.currentState
        let initialMode = scanner.currentMode
        let maxConn = Int(scanner.maxConnections)
        state.withLock { locked in
            locked.scannerState = initialState
            locked.scannerMode = initialMode
            locked.maxGATTConnections = maxConn
        }
    }

    var port: UInt16? {
        state.withLock { $0.boundPort }
    }

    func currentStatus() -> BluetoothProxyStatus {
        state.withLock { Self.makeStatus(from: $0) }
    }

    private static func makeStatus(from locked: LockedState) -> BluetoothProxyStatus {
        BluetoothProxyStatus(
            isRunning: locked.boundPort != nil && !locked.stopped,
            scannerState: locked.scannerState,
            scannerMode: locked.scannerMode,
            connectedClients: locked.clients.count,
            activeGATTConnections: locked.activeGATTConnections,
            maxGATTConnections: locked.maxGATTConnections,
            lastWarning: locked.lastWarning
        )
    }

    private func emitStatusIfChanged() {
        let updated: BluetoothProxyStatus? = state.withLock { locked in
            let status = Self.makeStatus(from: locked)
            guard status != locked.lastEmittedStatus else { return nil }
            locked.lastEmittedStatus = status
            return status
        }
        if let updated {
            onStatusChange?(updated)
        }
    }

    func start() async throws -> UInt16 {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let allowedPeerIP = self.allowedPeerIP
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 16)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [weak self] channel in
                guard let self else { return channel.close() }
                return channel.pipeline.addHandler(ClientHandler(service: self, allowedPeerIP: allowedPeerIP))
            }
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)

        let channel: Channel
        do {
            channel = try await bootstrap.bind(host: bindHost, port: Int(preferredPort)).get()
        } catch {
            if preferredPort != 0 {
                do {
                    channel = try await bootstrap.bind(host: bindHost, port: 0).get()
                } catch {
                    try? await group.shutdownGracefully()
                    throw error
                }
            } else {
                try? await group.shutdownGracefully()
                throw error
            }
        }

        guard let actualPort = channel.localAddress?.port.map(UInt16.init), actualPort != 0 else {
            try? await channel.close()
            try? await group.shutdownGracefully()
            throw RuntimeError.startup("Could not determine Bluetooth proxy listening port.")
        }

        scanner.setEventHandler { [weak self] event in
            self?.handleScannerEvent(event)
        }

        let keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.keepaliveIntervalNanoseconds)
                guard !Task.isCancelled else { break }
                self?.sendKeepalives()
            }
        }

        state.withLock { locked in
            locked.group = group
            locked.serverChannel = channel
            locked.boundPort = actualPort
            locked.keepaliveTask = keepaliveTask
            locked.stopped = false
            locked.lastWarning = nil
        }
        emitStatusIfChanged()

        return actualPort
    }

    func stop() async {
        scanner.setEventHandler(nil)
        scanner.disconnectAll()
        scanner.stopScanning()

        let (group, serverChannel, clients, flushTask, keepaliveTask) = state.withLock {
            locked
                -> (MultiThreadedEventLoopGroup?, Channel?, [Channel], Task<Void, Never>?, Task<Void, Never>?) in
            locked.stopped = true
            let result = (
                locked.group,
                locked.serverChannel,
                locked.clients.values.map(\.channel),
                locked.flushTask,
                locked.keepaliveTask
            )
            locked.group = nil
            locked.serverChannel = nil
            locked.boundPort = nil
            locked.clients.removeAll()
            locked.pendingAdvertisements.removeAll()
            locked.flushTask = nil
            locked.keepaliveTask = nil
            locked.activeGATTConnections = 0
            locked.scannerState = .idle
            locked.lastWarning = nil
            return result
        }
        emitStatusIfChanged()

        flushTask?.cancel()
        keepaliveTask?.cancel()

        for client in clients {
            try? await client.close()
        }
        if let serverChannel {
            try? await serverChannel.close()
        }
        if let group {
            try? await group.shutdownGracefully()
        }
    }

    func localServiceAnnouncement(port: UInt16) -> MDNSLocalService {
        MDNSLocalService(
            instanceName: identity.name,
            serviceType: "_esphomelib._tcp.local",
            hostName: "\(identity.name).local",
            ipv4: bindHost,
            port: port,
            txtRecords: [
                "friendly_name": identity.friendlyName,
                "version": ESPHomeProxyIdentity.esphomeVersion,
                "mac": identity.compactMAC,
                "platform": "macOS",
                "board": "mac",
                "network": "ethernet",
            ]
        )
    }

    static func defaultIdentity(directory: URL) -> ESPHomeProxyIdentity {
        let seed = "\(ProcessInfo.processInfo.hostName):\(directory.standardizedFileURL.path)"
        let digest = SHA256.hash(data: Data(seed.utf8))
        var bytes = Array(digest.prefix(6))
        bytes[0] = (bytes[0] | 0x02) & 0xFE
        let mac = BLEAdvertisementEncoder.formatMACAddress(BLEAdvertisementEncoder.macAddressUInt64(from: bytes))
        return ESPHomeProxyIdentity(macAddress: mac)
    }

    private func registerClient(id: UUID, channel: Channel) {
        let now = ProcessInfo.processInfo.systemUptime
        let accepted = state.withLock { locked -> Bool in
            guard !locked.stopped else { return false }
            locked.clients[id] = ClientConnection(channel: channel, identity: identity, now: now)
            return true
        }
        if !accepted {
            channel.close(promise: nil)
        } else {
            emitStatusIfChanged()
        }
    }

    private func unregisterClient(id: UUID) {
        let (shouldStopScanning, noClientsLeft) = state.withLock { locked -> (Bool, Bool) in
            let hadSubscribers = locked.clients.values.contains { $0.session.isSubscribedToAdvertisements }
            locked.clients.removeValue(forKey: id)
            let hasSubscribers = locked.clients.values.contains { $0.session.isSubscribedToAdvertisements }
            if !hasSubscribers {
                locked.pendingAdvertisements.removeAll()
                locked.flushTask?.cancel()
                locked.flushTask = nil
            }
            if locked.clients.isEmpty {
                locked.activeGATTConnections = 0
            }
            return (hadSubscribers && !hasSubscribers, locked.clients.isEmpty)
        }
        if noClientsLeft {
            scanner.disconnectAll()
        }
        if shouldStopScanning {
            scanner.stopScanning()
        }
        emitStatusIfChanged()
    }

    private func handleFrame(_ frame: ESPHomeFrame, from id: UUID, channel: Channel) {
        let now = ProcessInfo.processInfo.systemUptime
        let scannerState = scanner.currentState
        let scannerMode = scanner.currentMode

        let outcome = state.withLock {
            locked
                -> (actions: [ESPHomeSessionAction], startScan: Bool, stopScan: Bool, failed: Bool) in
            guard let client = locked.clients[id] else {
                return ([], false, false, false)
            }
            let hadSubscribers = locked.clients.values.contains { $0.session.isSubscribedToAdvertisements }
            client.lastActivity = now
            do {
                let actions = try client.session.handle(
                    frame,
                    scannerState: scannerState,
                    scannerMode: scannerMode
                )
                let hasSubscribers = locked.clients.values.contains { $0.session.isSubscribedToAdvertisements }
                if !hasSubscribers {
                    locked.pendingAdvertisements.removeAll()
                    locked.flushTask?.cancel()
                    locked.flushTask = nil
                }
                return (actions, !hadSubscribers && hasSubscribers, hadSubscribers && !hasSubscribers, false)
            } catch {
                return ([], false, false, true)
            }
        }

        if outcome.failed {
            channel.close(promise: nil)
            return
        }

        for action in outcome.actions {
            switch action {
            case .send(let response):
                write(frame: response, to: channel)
            case .subscribed, .unsubscribed:
                break
            case .subscribeConnectionsFree:
                scanner.requestConnectionsFree()
            case .deviceRequest(let address, let requestType):
                switch requestType {
                case .connect, .connectV3WithCache, .connectV3WithoutCache:
                    scanner.connect(address: address)
                case .disconnect:
                    scanner.disconnect(address: address)
                case .clearCache, .pair, .unpair:
                    let unsupported = ESPHomeSessionStateMachine.encodeGATTErrorResponse(
                        address: address,
                        handle: 0,
                        error: Int32(ENOTSUP)
                    )
                    write(frame: unsupported, to: channel)
                }
            case .gattGetServices(let address):
                scanner.getServices(address: address)
            case .gattRead(let address, let handle):
                scanner.readCharacteristic(address: address, handle: handle)
            case .gattWrite(let address, let handle, let response, let data):
                scanner.writeCharacteristic(address: address, handle: handle, response: response, data: data)
            case .gattReadDescriptor(let address, let handle):
                scanner.readDescriptor(address: address, handle: handle)
            case .gattWriteDescriptor(let address, let handle, let data):
                scanner.writeDescriptor(address: address, handle: handle, data: data)
            case .gattNotify(let address, let handle, let enable):
                scanner.setNotify(address: address, handle: handle, enable: enable)
            case .scannerSetMode(let mode):
                scanner.setScanMode(mode)
            case .close:
                channel.close(promise: nil)
            }
        }

        if outcome.startScan {
            scanner.startScanning()
        } else if outcome.stopScan {
            scanner.stopScanning()
        }
    }

    private func handleScannerEvent(_ event: BluetoothScannerEvent) {
        switch event {
        case .advertisement(let advertisement):
            enqueueAdvertisement(advertisement)
        case .stateChanged(let scannerState, let scannerMode):
            state.withLock { locked in
                locked.scannerState = scannerState
                locked.scannerMode = scannerMode
                if scannerState == .running {
                    locked.lastWarning = nil
                }
            }
            emitStatusIfChanged()
            let frame = ESPHomeSessionStateMachine.encodeScannerStateResponse(
                state: scannerState,
                mode: scannerMode
            )
            broadcastToAdSubscribers(frame)
        case .connectionsFreeChanged(let free, let limit, let allocated):
            let frame = ESPHomeSessionStateMachine.encodeConnectionsFreeResponse(
                free: free,
                limit: limit,
                allocated: allocated
            )
            let subscribers = state.withLock { locked -> [Channel] in
                locked.activeGATTConnections = allocated.count
                locked.maxGATTConnections = Int(limit)
                return locked.clients.values
                    .filter { $0.session.isSubscribedToConnectionsFree }
                    .map(\.channel)
            }
            emitStatusIfChanged()
            for channel in subscribers {
                write(frame: frame, to: channel)
            }
        case .connectionChanged(let address, let connected, let mtu, let error):
            broadcastToAuthenticatedClients(
                ESPHomeSessionStateMachine.encodeDeviceConnectionResponse(
                    address: address,
                    connected: connected,
                    mtu: mtu,
                    error: error
                )
            )
        case .gattServices(let address, let services):
            broadcastToAuthenticatedClients(
                ESPHomeSessionStateMachine.encodeGATTGetServicesResponse(
                    address: address,
                    services: services
                )
            )
        case .gattServicesDone(let address):
            broadcastToAuthenticatedClients(
                ESPHomeSessionStateMachine.encodeGATTGetServicesDoneResponse(address: address)
            )
        case .gattReadResponse(let address, let handle, let data):
            broadcastToAuthenticatedClients(
                ESPHomeSessionStateMachine.encodeGATTReadResponse(address: address, handle: handle, data: data)
            )
        case .gattWriteResponse(let address, let handle):
            broadcastToAuthenticatedClients(
                ESPHomeSessionStateMachine.encodeGATTWriteResponse(address: address, handle: handle)
            )
        case .gattNotifyResponse(let address, let handle):
            broadcastToAuthenticatedClients(
                ESPHomeSessionStateMachine.encodeGATTNotifyResponse(address: address, handle: handle)
            )
        case .gattNotifyData(let address, let handle, let data):
            broadcastToAuthenticatedClients(
                ESPHomeSessionStateMachine.encodeGATTNotifyDataResponse(address: address, handle: handle, data: data)
            )
        case .gattError(let address, let handle, let error):
            broadcastToAuthenticatedClients(
                ESPHomeSessionStateMachine.encodeGATTErrorResponse(address: address, handle: handle, error: error)
            )
        case .warning(let message):
            state.withLock { locked in
                locked.lastWarning = message
            }
            emitStatusIfChanged()
            onWarning?(message)
        }
    }

    private func broadcastToAdSubscribers(_ frame: ESPHomeFrame) {
        let subscribers = state.withLock { locked in
            locked.clients.values
                .filter { $0.session.isSubscribedToAdvertisements }
                .map(\.channel)
        }
        for channel in subscribers {
            write(frame: frame, to: channel)
        }
    }

    private func broadcastToAuthenticatedClients(_ frame: ESPHomeFrame) {
        let channels = state.withLock { locked in
            locked.clients.values
                .filter { $0.session.hasSaidHello }
                .map(\.channel)
        }
        for channel in channels {
            write(frame: frame, to: channel)
        }
    }

    private func enqueueAdvertisement(_ advertisement: BLEAdvertisement) {
        let immediateBatch: ([BLEAdvertisement], [Channel])? = state.withLock { locked in
            guard !locked.stopped else { return nil }
            let subscribers = locked.clients.values
                .filter { $0.session.isSubscribedToAdvertisements }
                .map(\.channel)
            guard !subscribers.isEmpty else { return nil }
            locked.pendingAdvertisements.append(advertisement)
            if locked.pendingAdvertisements.count >= Self.maxBatchSize {
                let batch = locked.pendingAdvertisements
                locked.pendingAdvertisements.removeAll(keepingCapacity: true)
                locked.flushTask?.cancel()
                locked.flushTask = nil
                return (batch, subscribers)
            }
            if locked.flushTask == nil {
                locked.flushTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: Self.batchFlushIntervalNanoseconds)
                    guard !Task.isCancelled else { return }
                    self?.flushPendingAdvertisements()
                }
            }
            return nil
        }

        if let (batch, subscribers) = immediateBatch {
            let frame = ESPHomeSessionStateMachine.encodeRawAdvertisementsResponse(batch)
            for channel in subscribers {
                write(frame: frame, to: channel)
            }
        }
    }

    private func flushPendingAdvertisements() {
        let work: ([BLEAdvertisement], [Channel])? = state.withLock { locked in
            locked.flushTask = nil
            guard !locked.stopped, !locked.pendingAdvertisements.isEmpty else { return nil }
            let subscribers = locked.clients.values
                .filter { $0.session.isSubscribedToAdvertisements }
                .map(\.channel)
            let batch = locked.pendingAdvertisements
            locked.pendingAdvertisements.removeAll(keepingCapacity: true)
            guard !subscribers.isEmpty else { return nil }
            return (batch, subscribers)
        }
        guard let (batch, subscribers) = work else { return }
        let frame = ESPHomeSessionStateMachine.encodeRawAdvertisementsResponse(batch)
        for channel in subscribers {
            write(frame: frame, to: channel)
        }
    }

    private func sendKeepalives() {
        let now = ProcessInfo.processInfo.systemUptime
        let (activeChannels, staleChannels) = state.withLock { locked -> ([Channel], [Channel]) in
            guard !locked.stopped else { return ([], []) }
            var active: [Channel] = []
            var stale: [Channel] = []
            for client in locked.clients.values {
                if now - client.lastActivity > Self.idleTimeoutSeconds {
                    stale.append(client.channel)
                } else if client.session.hasSaidHello {
                    active.append(client.channel)
                }
            }
            return (active, stale)
        }

        let ping = ESPHomeSessionStateMachine.encodePingRequest()
        for channel in activeChannels {
            write(frame: ping, to: channel)
        }
        for channel in staleChannels {
            channel.close(promise: nil)
        }
    }

    private func write(frame: ESPHomeFrame, to channel: Channel) {
        let encoded = frame.encodePlaintext()
        channel.eventLoop.execute {
            guard channel.isActive else { return }
            var buffer = channel.allocator.buffer(capacity: encoded.count)
            buffer.writeBytes(encoded)
            channel.writeAndFlush(buffer, promise: nil)
        }
    }
}
