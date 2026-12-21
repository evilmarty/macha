import Foundation
import NIOCore
import NIOPosix
import os
import XCTest
@testable import MachaCore

private final class MockBluetoothScanner: BluetoothScannerBackend, @unchecked Sendable {
    private struct State {
        var scannerState: ESPHomeBluetoothScannerState = .idle
        var scannerMode: ESPHomeBluetoothScannerMode = .passive
        var handler: (@Sendable (BluetoothScannerEvent) -> Void)?
        var startCount = 0
        var stopCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var currentState: ESPHomeBluetoothScannerState { state.withLock { $0.scannerState } }
    var currentMode: ESPHomeBluetoothScannerMode { state.withLock { $0.scannerMode } }
    var supportsPassiveScan: Bool { true }
    var startCount: Int { state.withLock { $0.startCount } }
    var stopCount: Int { state.withLock { $0.stopCount } }

    func setEventHandler(_ handler: (@Sendable (BluetoothScannerEvent) -> Void)?) {
        state.withLock { $0.handler = handler }
    }

    func startScanning() {
        let handler = state.withLock { locked -> (@Sendable (BluetoothScannerEvent) -> Void)? in
            locked.startCount += 1
            locked.scannerState = .running
            return locked.handler
        }
        handler?(.stateChanged(.running, .passive))
    }

    func stopScanning() {
        let handler = state.withLock { locked -> (@Sendable (BluetoothScannerEvent) -> Void)? in
            locked.stopCount += 1
            locked.scannerState = .idle
            return locked.handler
        }
        handler?(.stateChanged(.idle, .passive))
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
                channel.pipeline.addHandler(TestClientCollector(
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
            address: 0x112233445566,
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
        XCTAssertTrue(frames.contains { $0.messageType == ESPHomeMessageType.bluetoothLERawAdvertisementsResponse.rawValue })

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
                channel.pipeline.addHandler(TestClientCollector(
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
        query.append(contentsOf: [0x00, 0x0C, 0x00, 0x01]) // PTR, IN
        XCTAssertTrue(mdnsQueryMatchesLocalService(query, service: service))

        // Build an unrelated query
        var otherQuery = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        otherQuery.append(mdnsEncodeDNSName("_hap._tcp.local"))
        otherQuery.append(contentsOf: [0x00, 0x0C, 0x00, 0x01])
        XCTAssertFalse(mdnsQueryMatchesLocalService(otherQuery, service: service))
    }
}
