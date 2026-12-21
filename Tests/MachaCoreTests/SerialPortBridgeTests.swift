import Darwin
import Foundation
import XCTest

@testable import MachaCore

final class SerialPortBridgeTests: XCTestCase {
    func testConfigurationValidation() {
        XCTAssertTrue(SerialPortConfiguration.isValidDevicePath("/dev/cu.usbserial-1410"))
        XCTAssertTrue(SerialPortConfiguration.isValidDevicePath("/dev/cu.usbmodem1234"))
        XCTAssertFalse(SerialPortConfiguration.isValidDevicePath("/dev/cu."))
        XCTAssertFalse(SerialPortConfiguration.isValidDevicePath("/dev/tty.usbserial-1410"))
        XCTAssertFalse(SerialPortConfiguration.isValidDevicePath("/dev/cu.foo/bar"))
        XCTAssertFalse(SerialPortConfiguration.isValidDevicePath("/dev/cu.foo bar"))
        XCTAssertFalse(SerialPortConfiguration.isValidDevicePath("/tmp/cu.usbserial"))

        XCTAssertTrue(SerialPortConfiguration.isValidBaudRate(9_600))
        XCTAssertTrue(SerialPortConfiguration.isValidBaudRate(115_200))
        XCTAssertTrue(SerialPortConfiguration.isValidBaudRate(921_600))
        XCTAssertFalse(SerialPortConfiguration.isValidBaudRate(0))
        XCTAssertFalse(SerialPortConfiguration.isValidBaudRate(5_000_000))
    }

    func testPreferencesSerialPortPersistenceAndValidation() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = try MachaPreferences(defaults: defaults)
        XCTAssertTrue(initial.serialPortConfigurations.isEmpty)

        let configs = [
            SerialPortConfiguration(devicePath: "/dev/cu.usbserial-2", baudRate: 57_600),
            SerialPortConfiguration(devicePath: "/dev/cu.usbserial-1", baudRate: 115_200),
        ]
        MachaPreferences.saveSerialPortConfigurations(configs, to: defaults)

        let reloaded = try MachaPreferences(defaults: defaults)
        XCTAssertEqual(
            reloaded.serialPortConfigurations,
            [
                SerialPortConfiguration(devicePath: "/dev/cu.usbserial-1", baudRate: 115_200),
                SerialPortConfiguration(devicePath: "/dev/cu.usbserial-2", baudRate: 57_600),
            ])

        defaults.set(
            [["devicePath": "/dev/tty.bad", "baudRate": 115_200]], forKey: MachaPreferences.serialPortConfigurationsKey)
        XCTAssertThrowsError(try MachaPreferences(defaults: defaults))

        defaults.set(
            [["devicePath": "/dev/cu.usbserial-1", "baudRate": 99_999_999]],
            forKey: MachaPreferences.serialPortConfigurationsKey)
        XCTAssertThrowsError(try MachaPreferences(defaults: defaults))
    }

    func testExtractRequestedDevicePathsFromOptions() throws {
        let options: [String: Any] = [
            "serial": [
                "port": "/dev/cu.usbserial-1410",
                "adapter": "ezsp",
            ],
            "devices": [
                "/dev/cu.usbmodem0001",
                "/dev/ttyUSB0",
                "/dev/cu.usbserial-1410",
                "/dev/cu.bad path",
            ],
            "nested": [
                "deep": ["path": "/dev/cu.SLAB_USBtoUART"]
            ],
        ]

        let optionsData = try JSONSerialization.data(withJSONObject: options)
        let extracted = SerialPortDeviceSelection.extractRequestedDevicePaths(from: optionsData)
        XCTAssertEqual(
            extracted,
            [
                "/dev/cu.SLAB_USBtoUART",
                "/dev/cu.usbmodem0001",
                "/dev/cu.usbserial-1410",
            ])
    }

    func testRegistryExclusiveClaimAndRelease() async throws {
        let registry = SerialPortRegistry()
        let zigbee = SerialPortConfiguration(devicePath: "/dev/cu.usbserial-zigbee", baudRate: 115_200)
        let zwave = SerialPortConfiguration(devicePath: "/dev/cu.usbserial-zwave", baudRate: 115_200)

        try await registry.claim([zigbee.devicePath], for: "zigbee2mqtt")

        do {
            try await registry.claim([zigbee.devicePath], for: "other_app")
            XCTFail("Expected busy error when claiming an already claimed device")
        } catch let error as SerialPortError {
            XCTAssertEqual(error, .busy(zigbee.devicePath, owner: "zigbee2mqtt"))
        }

        // claimAvailable skips busy devices and claims the remaining unclaimed ones
        let partial = await registry.claimAvailable([zigbee.devicePath, zwave.devicePath], for: "zwave_js")
        XCTAssertEqual(partial.claimed, [zwave.devicePath])
        XCTAssertEqual(partial.skipped.count, 1)
        XCTAssertEqual(partial.skipped.first?.path, zigbee.devicePath)
        XCTAssertEqual(partial.skipped.first?.owner, "zigbee2mqtt")

        // Releasing frees the device for another app
        await registry.releaseAll(for: "zigbee2mqtt")
        try await registry.claim([zigbee.devicePath], for: "other_app")
        await registry.releaseAll(for: "other_app")
        await registry.releaseAll(for: "zwave_js")
    }

    func testSerialPortBridgeBidirectionalPTYAndDisconnect() throws {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
            XCTFail("openpty failed: errno \(errno)")
            return
        }
        guard let slaveNamePtr = ptsname(masterFD) else {
            Darwin.close(masterFD)
            Darwin.close(slaveFD)
            XCTFail("ptsname returned nil")
            return
        }
        let slavePath = String(cString: slaveNamePtr)
        // Close our extra slave fd after SerialPortBridge opens it so closing master triggers EOF/HUP.
        var masterClosed = false
        defer {
            if !masterClosed { Darwin.close(masterFD) }
        }

        let disconnectExpectation = expectation(description: "disconnect callback fired")
        let bridge = try SerialPortBridge(
            devicePath: slavePath,
            baudRate: 115_200,
            validateDevicePath: false,
            exclusive: false,
            onDisconnect: { path, _ in
                XCTAssertEqual(path, slavePath)
                disconnectExpectation.fulfill()
            }
        )
        Darwin.close(slaveFD)
        defer { bridge.close() }

        // Host -> Guest transfer
        let hostPayload = Data("hello-from-dongle\n".utf8)
        let writtenHost = hostPayload.withUnsafeBytes { ptr in
            Darwin.write(masterFD, ptr.baseAddress, hostPayload.count)
        }
        XCTAssertEqual(writtenHost, hostPayload.count)

        let receivedByGuest = try readExact(from: bridge.guestReadHandle.fileDescriptor, count: hostPayload.count)
        XCTAssertEqual(receivedByGuest, hostPayload)

        // Guest -> Host transfer
        let guestPayload = Data("hello-from-guest\n".utf8)
        let writtenGuest = guestPayload.withUnsafeBytes { ptr in
            Darwin.write(bridge.guestWriteHandle.fileDescriptor, ptr.baseAddress, guestPayload.count)
        }
        XCTAssertEqual(writtenGuest, guestPayload.count)

        let receivedByHost = try readExact(from: masterFD, count: guestPayload.count)
        XCTAssertEqual(receivedByHost, guestPayload)

        // Closing master side simulates USB unplug -> triggers disconnect callback
        Darwin.close(masterFD)
        masterClosed = true
        wait(for: [disconnectExpectation], timeout: 3.0)

        // Repeated close() must be safe and idempotent
        bridge.close()
        bridge.close()
    }

    func testSerialPortBridgeReconnectsAfterDisconnect() throws {
        // Create first PTY pair
        var master1: Int32 = -1
        var slave1: Int32 = -1
        var nameBuf1 = [CChar](repeating: 0, count: 1024)
        guard openpty(&master1, &slave1, &nameBuf1, nil, nil) == 0 else {
            throw XCTSkip("openpty unavailable")
        }
        var master1Closed = false
        defer {
            if !master1Closed { Darwin.close(master1) }
            Darwin.close(slave1)
        }
        let slavePath1 = String(decoding: nameBuf1.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)

        // Create second PTY pair to simulate re-plugged dongle
        var master2: Int32 = -1
        var slave2: Int32 = -1
        var nameBuf2 = [CChar](repeating: 0, count: 1024)
        guard openpty(&master2, &slave2, &nameBuf2, nil, nil) == 0 else {
            throw XCTSkip("openpty unavailable")
        }
        defer {
            Darwin.close(master2)
            Darwin.close(slave2)
        }
        let slavePath2 = String(decoding: nameBuf2.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)

        let disconnectExp = expectation(description: "disconnect callback")
        let reconnectExp = expectation(description: "reconnect callback")
        let bridge = try SerialPortBridge(
            devicePath: slavePath1,
            baudRate: 115_200,
            validateDevicePath: false,
            exclusive: false,
            onDisconnect: { _, _ in disconnectExp.fulfill() },
            onReconnect: { _ in reconnectExp.fulfill() }
        )
        defer { bridge.close() }

        // Simulate unplug by closing first master PTY
        Darwin.close(master1)
        master1Closed = true
        wait(for: [disconnectExp], timeout: 3.0)

        // Guest writes while disconnected are drained safely without blocking
        let droppedPayload = Data("while-disconnected\n".utf8)
        let droppedWritten = droppedPayload.withUnsafeBytes { ptr in
            Darwin.write(bridge.guestWriteHandle.fileDescriptor, ptr.baseAddress, droppedPayload.count)
        }
        XCTAssertEqual(droppedWritten, droppedPayload.count)

        // Reconnect to second PTY
        XCTAssertTrue(bridge.attemptReconnect(to: slavePath2))
        wait(for: [reconnectExp], timeout: 3.0)

        // Bidirectional I/O works again on the same guest pipes
        let hostPayload = Data("reconnected-host\n".utf8)
        XCTAssertEqual(
            hostPayload.withUnsafeBytes { Darwin.write(master2, $0.baseAddress, hostPayload.count) },
            hostPayload.count
        )
        XCTAssertEqual(
            try readExact(from: bridge.guestReadHandle.fileDescriptor, count: hostPayload.count), hostPayload)

        let guestPayload = Data("reconnected-guest\n".utf8)
        XCTAssertEqual(
            guestPayload.withUnsafeBytes {
                Darwin.write(bridge.guestWriteHandle.fileDescriptor, $0.baseAddress, guestPayload.count)
            },
            guestPayload.count
        )
        XCTAssertEqual(try readExact(from: master2, count: guestPayload.count), guestPayload)
    }

    func testSerialPortBridgeRejectsNonCharacterDevice() throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("not-a-serial-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: tempFile.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: tempFile) }

        XCTAssertThrowsError(
            try SerialPortBridge(
                devicePath: tempFile.path,
                baudRate: 115_200,
                validateDevicePath: false,
                exclusive: false
            )
        ) { error in
            XCTAssertEqual(error as? SerialPortError, .notCharacterDevice(tempFile.path))
        }
    }

    func testExtractAndResolveByIDDevicePathsFromOptions() throws {
        let hostDevices = [
            HostSerialDeviceInfo(
                devicePath: "/dev/cu.usbserial-1410",
                vendorID: 0x10C4,
                productID: 0xEA60,
                vendorName: "Nabu Casa",
                productName: "SkyConnect v1.0",
                serialNumber: "48a1b2c3",
                interfaceNumber: 0
            )
        ]
        let byID = try XCTUnwrap(hostDevices[0].byID)
        let options: [String: Any] = [
            "serial": ["port": byID],
            "backup_port": "/dev/cu.usbmodem201",
            "bad_traversal": "/dev/serial/by-id/../tty0",
            "bad_nested": "/dev/serial/by-id/sub/dev",
        ]
        let data = try JSONSerialization.data(withJSONObject: options)

        XCTAssertEqual(
            SerialPortDeviceSelection.extractRequestedDevicePaths(from: data),
            ["/dev/cu.usbmodem201", byID].sorted()
        )
        XCTAssertEqual(
            SerialPortDeviceSelection.resolveRequestedDevicePaths(from: data, hostDevices: hostDevices),
            ["/dev/cu.usbmodem201", "/dev/cu.usbserial-1410"]
        )
    }

    func testPrepareCoreSerialPortsSkipsAppReservedAndBusyDevicesAndAddsByIDAliases() async throws {
        let registry = SerialPortRegistry()
        try await registry.claim(["/dev/cu.usbserial-busy"], for: "zwave_js")

        let configured = [
            SerialPortConfiguration(devicePath: "/dev/cu.usbserial-core", baudRate: 115_200),
            SerialPortConfiguration(devicePath: "/dev/cu.usbserial-busy", baudRate: 115_200),
            SerialPortConfiguration(devicePath: "/dev/cu.usbserial-app", baudRate: 57_600),
        ]
        let hostDevices = [
            HostSerialDeviceInfo(
                devicePath: "/dev/cu.usbserial-core",
                vendorID: 0x10C4,
                productID: 0xEA60,
                vendorName: "Nabu Casa",
                productName: "SkyConnect v1.0",
                serialNumber: "48a1b2c3",
                interfaceNumber: 0
            )
        ]

        final class MessageCollector: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var messages: [String] = []
            func append(_ message: String) {
                lock.lock()
                messages.append(message)
                lock.unlock()
            }
        }
        let collector = MessageCollector()

        let specs = await MachaRuntime.prepareCoreSerialPorts(
            configured: configured,
            hostDevices: hostDevices,
            reservedAppDevices: ["/dev/cu.usbserial-app": "zigbee2mqtt"],
            registry: registry,
            report: { collector.append($0) }
        )

        XCTAssertEqual(specs.count, 1)
        XCTAssertEqual(specs[0].devicePath, "/dev/cu.usbserial-core")
        XCTAssertEqual(specs[0].baudRate, 115_200)
        XCTAssertEqual(
            specs[0].guestAliases,
            [
                "/dev/serial/by-id/usb-Nabu_Casa_SkyConnect_v1.0_48a1b2c3-if00"
            ])
        XCTAssertTrue(specs[0].optional)

        let coreOwner = await registry.owner(of: "/dev/cu.usbserial-core")
        let appOwner = await registry.owner(of: "/dev/cu.usbserial-app")
        XCTAssertEqual(coreOwner, MachaRuntime.coreSerialPortOwner)
        XCTAssertNil(appOwner)
        XCTAssertTrue(
            collector.messages.contains { $0.contains("/dev/cu.usbserial-app") && $0.contains("zigbee2mqtt") })
        XCTAssertTrue(collector.messages.contains { $0.contains("/dev/cu.usbserial-busy") && $0.contains("zwave_js") })

        // Verify onError releases the registry claim
        specs[0].onError?("/dev/cu.usbserial-core", "Device disconnected")
        try await Task.sleep(for: .milliseconds(50))
        let releasedOwner = await registry.owner(of: "/dev/cu.usbserial-core")
        XCTAssertNil(releasedOwner)
    }

    private func readExact(from fd: Int32, count: Int, timeoutSeconds: TimeInterval = 3.0) throws -> Data {
        var result = Data()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var buffer = [UInt8](repeating: 0, count: count)
        while result.count < count {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                XCTFail("Timed out waiting to read \(count) bytes (got \(result.count))")
                break
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollResult = poll(&pfd, 1, Int32(max(10, min(500, remaining * 1000))))
            if pollResult > 0 {
                let n = Darwin.read(fd, &buffer, count - result.count)
                if n > 0 {
                    result.append(contentsOf: buffer[0..<n])
                } else if n == 0 {
                    break
                }
            }
        }
        return result
    }
}
