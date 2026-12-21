import Foundation
import NIOCore
import NIOPosix
import XCTest
import os

@testable import MachaCore

private final class MockBluetoothScanner: BluetoothScannerBackend, @unchecked Sendable {
    private struct State {
        var scannerState: ESPHomeBluetoothScannerState = .idle
        var scannerMode: ESPHomeBluetoothScannerMode = .passive
        var handler: (@Sendable (BluetoothScannerEvent) -> Void)?
        var startCount = 0
        var stopCount = 0
        var connectedAddresses: Set<UInt64> = []
        var disconnectAllCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var currentState: ESPHomeBluetoothScannerState { state.withLock { $0.scannerState } }
    var currentMode: ESPHomeBluetoothScannerMode { state.withLock { $0.scannerMode } }
    var supportsPassiveScan: Bool { true }
    var maxConnections: UInt32 { 3 }
    var startCount: Int { state.withLock { $0.startCount } }
    var stopCount: Int { state.withLock { $0.stopCount } }
    var disconnectAllCount: Int { state.withLock { $0.disconnectAllCount } }

    func setEventHandler(_ handler: (@Sendable (BluetoothScannerEvent) -> Void)?) {
        state.withLock { $0.handler = handler }
    }

    func startScanning() {
        let (handler, mode) = state.withLock {
            locked -> ((@Sendable (BluetoothScannerEvent) -> Void)?, ESPHomeBluetoothScannerMode) in
            locked.startCount += 1
            locked.scannerState = .running
            return (locked.handler, locked.scannerMode)
        }
        handler?(.stateChanged(.running, mode))
    }

    func stopScanning() {
        let (handler, mode) = state.withLock {
            locked -> ((@Sendable (BluetoothScannerEvent) -> Void)?, ESPHomeBluetoothScannerMode) in
            locked.stopCount += 1
            locked.scannerState = .idle
            return (locked.handler, locked.scannerMode)
        }
        handler?(.stateChanged(.idle, mode))
    }

    func setScanMode(_ mode: ESPHomeBluetoothScannerMode) {
        let (handler, currentState) = state.withLock {
            locked -> ((@Sendable (BluetoothScannerEvent) -> Void)?, ESPHomeBluetoothScannerState) in
            locked.scannerMode = mode
            return (locked.handler, locked.scannerState)
        }
        handler?(.stateChanged(currentState, mode))
    }

    func requestConnectionsFree() {
        let (handler, allocated) = state.withLock { ($0.handler, Array($0.connectedAddresses).sorted()) }
        handler?(
            .connectionsFreeChanged(
                free: maxConnections - UInt32(allocated.count),
                limit: maxConnections,
                allocated: allocated
            ))
    }

    func connect(address: UInt64) {
        let (handler, allocated) = state.withLock {
            locked -> ((@Sendable (BluetoothScannerEvent) -> Void)?, [UInt64]) in
            locked.connectedAddresses.insert(address)
            return (locked.handler, Array(locked.connectedAddresses).sorted())
        }
        handler?(.connectionChanged(address: address, connected: true, mtu: 185, error: 0))
        handler?(
            .connectionsFreeChanged(
                free: maxConnections - UInt32(allocated.count),
                limit: maxConnections,
                allocated: allocated
            ))
    }

    func disconnect(address: UInt64) {
        let (handler, allocated) = state.withLock {
            locked -> ((@Sendable (BluetoothScannerEvent) -> Void)?, [UInt64]) in
            locked.connectedAddresses.remove(address)
            return (locked.handler, Array(locked.connectedAddresses).sorted())
        }
        handler?(.connectionChanged(address: address, connected: false, mtu: 0, error: 0))
        handler?(
            .connectionsFreeChanged(
                free: maxConnections - UInt32(allocated.count),
                limit: maxConnections,
                allocated: allocated
            ))
    }

    func getServices(address: UInt64) {
        let handler = state.withLock { $0.handler }
        let service = ESPHomeBluetoothGATTService(
            uuid: ESPHomeBluetoothUUID.encode128Bit(Data([0x18, 0x0F])),
            handle: 1,
            characteristics: [
                ESPHomeBluetoothGATTCharacteristic(
                    uuid: ESPHomeBluetoothUUID.encode128Bit(Data([0x2A, 0x19])),
                    handle: 2,
                    properties: 0x12,
                    descriptors: []
                )
            ]
        )
        handler?(.gattServices(address: address, services: [service]))
        handler?(.gattServicesDone(address: address))
    }

    func readCharacteristic(address: UInt64, handle: UInt32) {
        emit(.gattReadResponse(address: address, handle: handle, data: Data([0x64])))
    }

    func writeCharacteristic(address: UInt64, handle: UInt32, response: Bool, data: Data) {
        emit(.gattWriteResponse(address: address, handle: handle))
    }

    func readDescriptor(address: UInt64, handle: UInt32) {
        emit(.gattReadResponse(address: address, handle: handle, data: Data([0x01, 0x00])))
    }

    func writeDescriptor(address: UInt64, handle: UInt32, data: Data) {
        emit(.gattWriteResponse(address: address, handle: handle))
    }

    func setNotify(address: UInt64, handle: UInt32, enable: Bool) {
        emit(.gattNotifyResponse(address: address, handle: handle))
        if enable {
            emit(.gattNotifyData(address: address, handle: handle, data: Data([0x5A])))
        }
    }

    func disconnectAll() {
        state.withLock { locked in
            locked.disconnectAllCount += 1
            locked.connectedAddresses.removeAll()
        }
    }

    func emit(_ event: BluetoothScannerEvent) {
        let handler = state.withLock { $0.handler }
        handler?(event)
    }
}

private final class TestClientCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private var decoder = ESPHomeFrameDecoder()
    private let onFrame: @Sendable (ESPHomeFrame) -> Void
    private let onClose: @Sendable () -> Void

    init(onFrame: @escaping @Sendable (ESPHomeFrame) -> Void, onClose: @escaping @Sendable () -> Void) {
        self.onFrame = onFrame
        self.onClose = onClose
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        guard let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty else { return }
        decoder.append(Data(bytes))
        while let frame = try? decoder.nextFrame() {
            onFrame(frame)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose()
    }
}

final class BluetoothProxyServiceTests: XCTestCase {
    func testHandshakeSubscribeReceivesAdvertisementsAndStopsOnDisconnect() async throws {
        let scanner = MockBluetoothScanner()
        let identity = ESPHomeProxyIdentity(macAddress: "02:AA:BB:CC:DD:EE")
        let service = BluetoothProxyService(
            bindHost: "127.0.0.1",
            preferredPort: 0,
            allowedPeerIP: "127.0.0.1",
            identity: identity,
            scanner: scanner
        )
        let port = try await service.start()
        defer {
            Task { await service.stop() }
        }

        let received = OSAllocatedUnfairLock(initialState: [ESPHomeFrame]())
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        let channel = try await ClientBootstrap(group: clientGroup)
            .channelInitializer { channel in
                channel.pipeline.addHandler(
                    TestClientCollector(
                        onFrame: { frame in received.withLock { $0.append(frame) } },
                        onClose: {}
                    ))
            }
            .connect(host: "127.0.0.1", port: Int(port))
            .get()

        func send(_ frame: ESPHomeFrame) async throws {
            let encoded = frame.encodePlaintext()
            var buffer = channel.allocator.buffer(capacity: encoded.count)
            buffer.writeBytes(encoded)
            try await channel.writeAndFlush(buffer)
        }

        var hello = ProtoWriter()
        hello.writeString(field: 1, value: "TestClient")
        try await send(ESPHomeFrame(messageType: ESPHomeMessageType.helloRequest.rawValue, payload: hello.data))
        try await send(ESPHomeFrame(messageType: ESPHomeMessageType.deviceInfoRequest.rawValue, payload: Data()))

        var sub = ProtoWriter()
        sub.writeUInt32(field: 1, value: 1)
        try await send(
            ESPHomeFrame(
                messageType: ESPHomeMessageType.subscribeBluetoothLEAdvertisementsRequest.rawValue,
                payload: sub.data
            )
        )

        // Wait for scanner to start
        for _ in 0..<40 {
            if scanner.startCount > 0 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(scanner.startCount, 1)

        let sampleAd = BLEAdvertisement(
            address: 0x1122_3344_5566,
            addressType: 0,
            rssi: -61,
            data: Data([0x02, 0x01, 0x06])
        )
        scanner.emit(.advertisement(sampleAd))

        for _ in 0..<40 {
            let hasRaw = received.withLock { frames in
                frames.contains { $0.messageType == ESPHomeMessageType.bluetoothLERawAdvertisementsResponse.rawValue }
            }
            if hasRaw { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let frames = received.withLock { $0 }
        XCTAssertTrue(frames.contains { $0.messageType == ESPHomeMessageType.helloResponse.rawValue })
        XCTAssertTrue(frames.contains { $0.messageType == ESPHomeMessageType.deviceInfoResponse.rawValue })
        XCTAssertTrue(frames.contains { $0.messageType == ESPHomeMessageType.bluetoothScannerStateResponse.rawValue })
        XCTAssertTrue(
            frames.contains { $0.messageType == ESPHomeMessageType.bluetoothLERawAdvertisementsResponse.rawValue })

        try await channel.close()
        for _ in 0..<40 {
            if scanner.stopCount > 0 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertGreaterThanOrEqual(scanner.stopCount, 1)
        try? await clientGroup.shutdownGracefully()
        await service.stop()
    }

    func testRejectsDisallowedPeerIP() async throws {
        let scanner = MockBluetoothScanner()
        let service = BluetoothProxyService(
            bindHost: "127.0.0.1",
            preferredPort: 0,
            allowedPeerIP: "192.0.2.99",
            identity: ESPHomeProxyIdentity(macAddress: "02:AA:BB:CC:DD:EE"),
            scanner: scanner
        )
        let port = try await service.start()

        let closed = OSAllocatedUnfairLock(initialState: false)
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        _ = try await ClientBootstrap(group: clientGroup)
            .channelInitializer { channel in
                channel.pipeline.addHandler(
                    TestClientCollector(
                        onFrame: { _ in },
                        onClose: { closed.withLock { $0 = true } }
                    ))
            }
            .connect(host: "127.0.0.1", port: Int(port))
            .get()

        for _ in 0..<40 {
            if closed.withLock({ $0 }) { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(closed.withLock { $0 })
        try? await clientGroup.shutdownGracefully()
        await service.stop()
    }

    func testGuestOnlyMDNSAnnouncementEncodingAndQueryMatching() {
        let service = MDNSLocalService(
            instanceName: "macha-bluetooth-proxy",
            serviceType: "_esphomelib._tcp.local",
            hostName: "macha-bluetooth-proxy.local",
            ipv4: "192.168.64.1",
            port: 6053,
            txtRecords: ["friendly_name": "macHA Bluetooth Proxy", "mac": "02aabbccddee"]
        )

        let announcement = mdnsEncodeLocalServiceAnnouncement(service, ttl: 120)
        XCTAssertGreaterThan(announcement.count, 12)
        // QR=1, AA=1 (0x8400), ANCOUNT=4
        XCTAssertEqual(announcement[2], 0x84)
        XCTAssertEqual(announcement[3], 0x00)
        XCTAssertEqual(announcement[7], 4)

        // Build a synthetic mDNS PTR query for _esphomelib._tcp.local
        var query = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        query.append(mdnsEncodeDNSName("_esphomelib._tcp.local"))
        query.append(contentsOf: [0x00, 0x0C, 0x00, 0x01])  // PTR, IN
        XCTAssertTrue(mdnsQueryMatchesLocalService(query, service: service))

        // Build an unrelated query
        var otherQuery = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        otherQuery.append(mdnsEncodeDNSName("_hap._tcp.local"))
        otherQuery.append(contentsOf: [0x00, 0x0C, 0x00, 0x01])
        XCTAssertFalse(mdnsQueryMatchesLocalService(otherQuery, service: service))
    }

    func testActiveGATTConnectionFlowAndDisconnectCleanup() async throws {
        let scanner = MockBluetoothScanner()
        let service = BluetoothProxyService(
            bindHost: "127.0.0.1",
            preferredPort: 0,
            allowedPeerIP: "127.0.0.1",
            identity: ESPHomeProxyIdentity(macAddress: "02:AA:BB:CC:DD:EE"),
            scanner: scanner
        )
        let port = try await service.start()

        let received = OSAllocatedUnfairLock(initialState: [ESPHomeFrame]())
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ClientBootstrap(group: clientGroup)
            .channelInitializer { channel in
                channel.pipeline.addHandler(
                    TestClientCollector(
                        onFrame: { frame in received.withLock { $0.append(frame) } },
                        onClose: {}
                    ))
            }
            .connect(host: "127.0.0.1", port: Int(port))
            .get()

        func send(_ frame: ESPHomeFrame) async throws {
            let encoded = frame.encodePlaintext()
            var buffer = channel.allocator.buffer(capacity: encoded.count)
            buffer.writeBytes(encoded)
            try await channel.writeAndFlush(buffer)
        }

        let targetAddress: UInt64 = 0xAABB_CCDD_EEFF

        var hello = ProtoWriter()
        hello.writeString(field: 1, value: "GATTClient")
        try await send(ESPHomeFrame(messageType: ESPHomeMessageType.helloRequest.rawValue, payload: hello.data))
        try await send(
            ESPHomeFrame(
                messageType: ESPHomeMessageType.subscribeBluetoothConnectionsFreeRequest.rawValue,
                payload: Data()
            )
        )

        var connectReq = ProtoWriter()
        connectReq.writeUInt64(field: 1, value: targetAddress)
        connectReq.writeUInt32(field: 2, value: ESPHomeBluetoothDeviceRequestType.connectV3WithoutCache.rawValue)
        try await send(
            ESPHomeFrame(messageType: ESPHomeMessageType.bluetoothDeviceRequest.rawValue, payload: connectReq.data))

        var servicesReq = ProtoWriter()
        servicesReq.writeUInt64(field: 1, value: targetAddress)
        try await send(
            ESPHomeFrame(
                messageType: ESPHomeMessageType.bluetoothGATTGetServicesRequest.rawValue, payload: servicesReq.data)
        )

        var readReq = ProtoWriter()
        readReq.writeUInt64(field: 1, value: targetAddress)
        readReq.writeUInt32(field: 2, value: 2)
        try await send(
            ESPHomeFrame(messageType: ESPHomeMessageType.bluetoothGATTReadRequest.rawValue, payload: readReq.data))

        var notifyReq = ProtoWriter()
        notifyReq.writeUInt64(field: 1, value: targetAddress)
        notifyReq.writeUInt32(field: 2, value: 2)
        notifyReq.writeBool(field: 3, value: true)
        try await send(
            ESPHomeFrame(messageType: ESPHomeMessageType.bluetoothGATTNotifyRequest.rawValue, payload: notifyReq.data)
        )

        for _ in 0..<40 {
            let hasNotifyData = received.withLock { frames in
                frames.contains { $0.messageType == ESPHomeMessageType.bluetoothGATTNotifyDataResponse.rawValue }
            }
            if hasNotifyData { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let types = Set(received.withLock { $0.map(\.messageType) })
        XCTAssertTrue(types.contains(ESPHomeMessageType.bluetoothConnectionsFreeResponse.rawValue))
        XCTAssertTrue(types.contains(ESPHomeMessageType.bluetoothDeviceConnectionResponse.rawValue))
        XCTAssertTrue(types.contains(ESPHomeMessageType.bluetoothGATTGetServicesResponse.rawValue))
        XCTAssertTrue(types.contains(ESPHomeMessageType.bluetoothGATTGetServicesDoneResponse.rawValue))
        XCTAssertTrue(types.contains(ESPHomeMessageType.bluetoothGATTReadResponse.rawValue))
        XCTAssertTrue(types.contains(ESPHomeMessageType.bluetoothGATTNotifyResponse.rawValue))
        XCTAssertTrue(types.contains(ESPHomeMessageType.bluetoothGATTNotifyDataResponse.rawValue))

        try await channel.close()
        for _ in 0..<40 {
            if scanner.disconnectAllCount > 0 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertGreaterThanOrEqual(scanner.disconnectAllCount, 1)

        try? await clientGroup.shutdownGracefully()
        await service.stop()
    }

    func testLiveStatusReportingAcrossLifecycle() async throws {
        let scanner = MockBluetoothScanner()
        let statuses = OSAllocatedUnfairLock(initialState: [BluetoothProxyStatus]())
        let service = BluetoothProxyService(
            bindHost: "127.0.0.1",
            preferredPort: 0,
            allowedPeerIP: "127.0.0.1",
            identity: ESPHomeProxyIdentity(macAddress: "02:AA:BB:CC:DD:EE"),
            scanner: scanner,
            onStatusChange: { status in
                statuses.withLock { $0.append(status) }
            }
        )
        let port = try await service.start()
        XCTAssertEqual(service.currentStatus().isRunning, true)
        XCTAssertEqual(service.currentStatus().summaryText, "Listening — waiting for Home Assistant…")

        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ClientBootstrap(group: clientGroup)
            .channelInitializer { channel in
                channel.pipeline.addHandler(TestClientCollector(onFrame: { _ in }, onClose: {}))
            }
            .connect(host: "127.0.0.1", port: Int(port))
            .get()

        func send(_ frame: ESPHomeFrame) async throws {
            let encoded = frame.encodePlaintext()
            var buffer = channel.allocator.buffer(capacity: encoded.count)
            buffer.writeBytes(encoded)
            try await channel.writeAndFlush(buffer)
        }

        var hello = ProtoWriter()
        hello.writeString(field: 1, value: "StatusClient")
        try await send(ESPHomeFrame(messageType: ESPHomeMessageType.helloRequest.rawValue, payload: hello.data))
        try await send(
            ESPHomeFrame(
                messageType: ESPHomeMessageType.subscribeBluetoothLEAdvertisementsRequest.rawValue,
                payload: Data()
            )
        )
        var modeReq = ProtoWriter()
        modeReq.writeUInt32(field: 1, value: ESPHomeBluetoothScannerMode.active.rawValue)
        try await send(
            ESPHomeFrame(messageType: ESPHomeMessageType.bluetoothScannerSetModeRequest.rawValue, payload: modeReq.data)
        )
        var connectReq = ProtoWriter()
        connectReq.writeUInt64(field: 1, value: 0xAABB_CCDD_EEFF)
        connectReq.writeUInt32(field: 2, value: ESPHomeBluetoothDeviceRequestType.connectV3WithoutCache.rawValue)
        try await send(
            ESPHomeFrame(messageType: ESPHomeMessageType.bluetoothDeviceRequest.rawValue, payload: connectReq.data)
        )

        for _ in 0..<40 {
            let current = service.currentStatus()
            if current.connectedClients == 1 && current.scannerMode == .active && current.activeGATTConnections == 1 {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let connectedStatus = service.currentStatus()
        XCTAssertEqual(connectedStatus.connectedClients, 1)
        XCTAssertEqual(connectedStatus.scannerMode, .active)
        XCTAssertEqual(connectedStatus.activeGATTConnections, 1)
        XCTAssertEqual(connectedStatus.summaryText, "Connected · Active scan · 1/3 GATT")

        try await channel.close()
        try? await clientGroup.shutdownGracefully()
        await service.stop()

        XCTAssertFalse(service.currentStatus().isRunning)
        XCTAssertEqual(service.currentStatus().connectedClients, 0)
        XCTAssertGreaterThanOrEqual(statuses.withLock { $0.count }, 3)
    }
}
