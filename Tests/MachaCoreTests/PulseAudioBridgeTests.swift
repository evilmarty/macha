import Darwin
import Foundation
import XCTest
import os

@testable import MachaCore

final class PulseAudioBridgeTests: XCTestCase {
    private final class MockOutputStream: AudioOutputStream, @unchecked Sendable {
        struct Snapshot {
            var receivedData = Data()
            var corked: Bool
            var gain: Float = 1.0
            var muted = false
            var flushCount = 0
            var drainCount = 0
            var closed = false
        }

        let deviceUID: String?
        let sampleSpec: PulseAudioSampleSpec
        let onConsumed: @Sendable (Int) -> Void
        let state: OSAllocatedUnfairLock<Snapshot>

        init(
            deviceUID: String?,
            sampleSpec: PulseAudioSampleSpec,
            corked: Bool,
            onConsumed: @escaping @Sendable (Int) -> Void
        ) {
            self.deviceUID = deviceUID
            self.sampleSpec = sampleSpec
            self.onConsumed = onConsumed
            self.state = OSAllocatedUnfairLock(initialState: Snapshot(corked: corked))
        }

        func enqueue(_ data: Data) {
            state.withLock { $0.receivedData.append(data) }
            onConsumed(data.count)
        }

        func setCorked(_ corked: Bool) {
            state.withLock { $0.corked = corked }
        }

        func setVolume(_ gain: Float, muted: Bool) {
            state.withLock {
                $0.gain = gain
                $0.muted = muted
            }
        }

        func flush() {
            state.withLock { $0.flushCount += 1 }
        }

        func drain(completion: @escaping @Sendable () -> Void) {
            state.withLock { $0.drainCount += 1 }
            completion()
        }

        func bufferedBytes() -> Int { 0 }

        func close() {
            state.withLock { $0.closed = true }
        }
    }

    private final class MockOutputBackend: AudioOutputBackend, @unchecked Sendable {
        let streams = OSAllocatedUnfairLock<[MockOutputStream]>(initialState: [])

        func openOutputStream(
            deviceUID: String?,
            sampleSpec: PulseAudioSampleSpec,
            corked: Bool,
            onConsumed: @escaping @Sendable (Int) -> Void
        ) throws -> any AudioOutputStream {
            let stream = MockOutputStream(
                deviceUID: deviceUID,
                sampleSpec: sampleSpec,
                corked: corked,
                onConsumed: onConsumed
            )
            streams.withLock { $0.append(stream) }
            return stream
        }
    }

    private final class MockInputStream: AudioInputStream, @unchecked Sendable {
        struct Snapshot {
            var corked: Bool
            var flushCount = 0
            var closed = false
        }

        let deviceUID: String?
        let sampleSpec: PulseAudioSampleSpec
        let onData: @Sendable (Data) -> Void
        let state: OSAllocatedUnfairLock<Snapshot>

        init(
            deviceUID: String?,
            sampleSpec: PulseAudioSampleSpec,
            corked: Bool,
            onData: @escaping @Sendable (Data) -> Void
        ) {
            self.deviceUID = deviceUID
            self.sampleSpec = sampleSpec
            self.onData = onData
            self.state = OSAllocatedUnfairLock(initialState: Snapshot(corked: corked))
        }

        func emit(_ pcm: Data) {
            onData(pcm)
        }

        func setCorked(_ corked: Bool) {
            state.withLock { $0.corked = corked }
        }

        func flush() {
            state.withLock { $0.flushCount += 1 }
        }

        func close() {
            state.withLock { $0.closed = true }
        }
    }

    private final class MockInputBackend: AudioInputBackend, @unchecked Sendable {
        let denyPermission: Bool
        let streams = OSAllocatedUnfairLock<[MockInputStream]>(initialState: [])

        init(denyPermission: Bool = false) {
            self.denyPermission = denyPermission
        }

        func openInputStream(
            deviceUID: String?,
            sampleSpec: PulseAudioSampleSpec,
            corked: Bool,
            onData: @escaping @Sendable (Data) -> Void
        ) throws -> any AudioInputStream {
            if denyPermission {
                throw HostAudioCaptureError.permissionDenied
            }
            let stream = MockInputStream(
                deviceUID: deviceUID,
                sampleSpec: sampleSpec,
                corked: corked,
                onData: onData
            )
            streams.withLock { $0.append(stream) }
            return stream
        }
    }

    func testConfigFileGenerationMatchesSupervisorContract() {
        let clientConf = PulseAudioConfigFiles.pulseClientConf(
            defaultSink: "macha_output.speakers",
            defaultSource: "macha_input.mic"
        )
        XCTAssertTrue(clientConf.contains("default-server = unix:/run/audio/pulse.sock"))
        XCTAssertTrue(clientConf.contains("autospawn = no"))
        XCTAssertTrue(clientConf.contains("enable-shm = no"))
        XCTAssertTrue(clientConf.contains("default-sink = macha_output.speakers"))
        XCTAssertTrue(clientConf.contains("default-source = macha_input.mic"))

        let asound = PulseAudioConfigFiles.asoundConf()
        XCTAssertTrue(asound.contains("pcm.!default"))
        XCTAssertTrue(asound.contains("type pulse"))
        XCTAssertTrue(asound.contains("ctl.!default"))
    }

    func testHandshakeIntrospectionPlaybackStreamingAndTeardown() throws {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("macha-pa-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketURL = dir.appendingPathComponent("pulse.sock")
        let snapshot = HostAudioDeviceSnapshot(devices: [
            HostAudioDeviceInfo(
                uid: "BuiltInMic", name: "MacBook Pro Microphone", hasInput: true, hasOutput: false,
                isDefaultInput: true),
            HostAudioDeviceInfo(
                uid: "BuiltInSpeaker", name: "MacBook Pro Speakers", hasInput: false, hasOutput: true,
                isDefaultOutput: true),
            HostAudioDeviceInfo(
                uid: "USB_DAC", name: "USB DAC", hasInput: false, hasOutput: true, isDefaultOutput: false),
        ])
        let backend = MockOutputBackend()
        let inputBackend = MockInputBackend()
        let bridge = PulseAudioBridge(
            socketURL: socketURL,
            defaultSinkProfile: "macha_output.USB_DAC",
            defaultSourceProfile: "macha_input.BuiltInMic",
            enumerateAudio: { snapshot },
            outputBackend: backend,
            inputBackend: inputBackend
        )
        try bridge.start()
        defer { bridge.stop() }

        let fd = try connectUnixSocket(at: socketURL.path)
        defer { Darwin.close(fd) }

        var readBuffer = Data()

        // 1. AUTH
        var auth = PulseAudioTagWriter()
        auth.writeU32(PulseAudioCommand.auth.rawValue)
        auth.writeU32(1)
        auth.writeU32(35 | 0x8000_0000)  // client v35 + SHM flag
        auth.writeArbitrary(Data(repeating: 0, count: 256))
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: auth.data), to: fd)

        let authReply = try receiveFrame(from: fd, buffer: &readBuffer)
        var reader = PulseAudioTagReader(authReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 1)
        XCTAssertEqual(try reader.readU32(), 32)  // negotiated v32, SHM cleared

        // 2. SET_CLIENT_NAME
        var setName = PulseAudioTagWriter()
        setName.writeU32(PulseAudioCommand.setClientName.rawValue)
        setName.writeU32(2)
        setName.writeProplist(["application.name": Data("macha-test\0".utf8)])
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: setName.data), to: fd)

        let nameReply = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(nameReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 2)
        XCTAssertGreaterThan(try reader.readU32(), 0)

        // 3. GET_SERVER_INFO
        var serverInfo = PulseAudioTagWriter()
        serverInfo.writeU32(PulseAudioCommand.getServerInfo.rawValue)
        serverInfo.writeU32(3)
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: serverInfo.data), to: fd)

        let serverReply = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(serverReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 3)
        XCTAssertEqual(try reader.readString(), "pulseaudio")
        _ = try reader.readString()  // version
        _ = try reader.readString()  // user
        _ = try reader.readString()  // host
        _ = try reader.readSampleSpec()
        XCTAssertEqual(try reader.readString(), "macha_output.USB_DAC")
        XCTAssertEqual(try reader.readString(), "macha_input.BuiltInMic")

        // 4. CREATE_PLAYBACK_STREAM
        let spec = PulseAudioSampleSpec(format: .s16le, channels: 2, rate: 44_100)
        var create = PulseAudioTagWriter()
        create.writeU32(PulseAudioCommand.createPlaybackStream.rawValue)
        create.writeU32(4)
        create.writeSampleSpec(spec)
        create.writeChannelMap(.defaultMap(channels: 2))
        create.writeU32(0xFFFF_FFFF)  // default sink
        create.writeString(nil)
        create.writeU32(0xFFFF_FFFF)  // maxlength
        create.writeBool(false)  // corked
        create.writeU32(0xFFFF_FFFF)  // tlength
        create.writeU32(0xFFFF_FFFF)  // prebuf
        create.writeU32(0xFFFF_FFFF)  // minreq
        create.writeU32(0)  // syncid
        create.writeCVolume(.normal(channels: 2))
        for _ in 0..<7 { create.writeBool(false) }  // v12 flags
        create.writeBool(false)  // muted
        create.writeBool(false)  // adjust_latency
        create.writeProplist([:])
        create.writeBool(true)  // volume_set
        create.writeBool(false)  // early_requests
        create.writeBool(false)  // muted_set
        create.writeBool(false)  // dont_inhibit_auto_suspend
        create.writeBool(false)  // fail_on_suspend
        create.writeBool(false)  // relative_volume
        create.writeBool(false)  // passthrough
        create.writeU8(1)
        create.writeFormatInfo(.pcm)
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: create.data), to: fd)

        let createReply = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(createReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 4)
        let streamChannel = try reader.readU32()
        let sinkInputIndex = try reader.readU32()
        let missing = try reader.readU32()
        XCTAssertGreaterThan(missing, 0)
        _ = try reader.readU32()  // maxlength
        _ = try reader.readU32()  // tlength
        _ = try reader.readU32()  // prebuf
        _ = try reader.readU32()  // minreq
        XCTAssertEqual(try reader.readSampleSpec(), spec)
        _ = try reader.readChannelMap()
        _ = try reader.readU32()  // sink index
        XCTAssertEqual(try reader.readString(), "macha_output.USB_DAC")

        // Server sends STARTED event for uncorked stream
        let startedEvent = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(startedEvent.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.started.rawValue)
        XCTAssertEqual(try reader.readU32(), 0xFFFF_FFFF)
        XCTAssertEqual(try reader.readU32(), streamChannel)

        // 5. Stream PCM data and verify REQUEST flow control reply
        let pcm = Data(repeating: 0x2A, count: 1024)
        try sendFrame(PulseAudioFrame(channel: streamChannel, payload: pcm), to: fd)

        let requestEvent = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(requestEvent.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.request.rawValue)
        XCTAssertEqual(try reader.readU32(), 0xFFFF_FFFF)
        XCTAssertEqual(try reader.readU32(), streamChannel)
        XCTAssertEqual(try reader.readU32(), 1024)

        let mockStream = try XCTUnwrap(backend.streams.withLock { $0.first })
        XCTAssertEqual(mockStream.deviceUID, "USB_DAC")
        XCTAssertEqual(mockStream.state.withLock { $0.receivedData }, pcm)

        // 6. CORK, MUTE, DRAIN, DELETE
        var cork = PulseAudioTagWriter()
        cork.writeU32(PulseAudioCommand.corkPlaybackStream.rawValue)
        cork.writeU32(5)
        cork.writeU32(streamChannel)
        cork.writeBool(true)
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: cork.data), to: fd)
        let corkReply = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(corkReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 5)
        XCTAssertTrue(mockStream.state.withLock { $0.corked })

        var mute = PulseAudioTagWriter()
        mute.writeU32(PulseAudioCommand.setSinkInputMute.rawValue)
        mute.writeU32(6)
        mute.writeU32(sinkInputIndex)
        mute.writeBool(true)
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: mute.data), to: fd)
        let muteReply = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(muteReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 6)
        XCTAssertTrue(mockStream.state.withLock { $0.muted })

        var drain = PulseAudioTagWriter()
        drain.writeU32(PulseAudioCommand.drainPlaybackStream.rawValue)
        drain.writeU32(7)
        drain.writeU32(streamChannel)
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: drain.data), to: fd)
        let drainReply = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(drainReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 7)
        XCTAssertEqual(mockStream.state.withLock { $0.drainCount }, 1)

        var del = PulseAudioTagWriter()
        del.writeU32(PulseAudioCommand.deletePlaybackStream.rawValue)
        del.writeU32(8)
        del.writeU32(streamChannel)
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: del.data), to: fd)
        let delReply = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(delReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 8)
        XCTAssertTrue(mockStream.state.withLock { $0.closed })

        // 7. CREATE_RECORD_STREAM, capture PCM delivery, CORK, FLUSH, DELETE
        var record = PulseAudioTagWriter()
        record.writeU32(PulseAudioCommand.createRecordStream.rawValue)
        record.writeU32(9)
        record.writeSampleSpec(spec)
        record.writeChannelMap(.defaultMap(channels: 2))
        record.writeU32(0xFFFF_FFFF)  // default source
        record.writeString(nil)
        record.writeU32(0xFFFF_FFFF)  // maxlength
        record.writeBool(false)  // corked
        record.writeU32(0xFFFF_FFFF)  // fragsize
        for _ in 0..<7 { record.writeBool(false) }  // v12 flags
        record.writeBool(false)  // peak_detect
        record.writeBool(false)  // adjust_latency
        record.writeProplist([:])
        record.writeU32(0xFFFF_FFFF)  // direct_on_input
        record.writeBool(false)  // early_requests
        record.writeBool(false)  // dont_inhibit_auto_suspend
        record.writeBool(false)  // fail_on_suspend
        record.writeU8(1)
        record.writeFormatInfo(.pcm)
        record.writeCVolume(.normal(channels: 2))
        record.writeBool(false)  // muted
        record.writeBool(false)  // volume_set
        record.writeBool(false)  // muted_set
        record.writeBool(false)  // relative_volume
        record.writeBool(false)  // passthrough
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: record.data), to: fd)

        let recordReply = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(recordReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 9)
        let recordChannel = try reader.readU32()
        _ = try reader.readU32()  // source_output_index
        _ = try reader.readU32()  // maxlength
        _ = try reader.readU32()  // fragsize
        XCTAssertEqual(try reader.readSampleSpec(), spec)
        _ = try reader.readChannelMap()
        _ = try reader.readU32()  // source_index
        XCTAssertEqual(try reader.readString(), "macha_input.BuiltInMic")

        let recordStarted = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(recordStarted.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.started.rawValue)
        XCTAssertEqual(try reader.readU32(), 0xFFFF_FFFF)
        XCTAssertEqual(try reader.readU32(), recordChannel)

        let mockInput = try XCTUnwrap(inputBackend.streams.withLock { $0.first })
        XCTAssertEqual(mockInput.deviceUID, "BuiltInMic")
        let captured = Data(repeating: 0x55, count: 512)
        mockInput.emit(captured)
        let pcmFrame = try receiveFrame(from: fd, buffer: &readBuffer)
        XCTAssertEqual(pcmFrame.channel, recordChannel)
        XCTAssertEqual(pcmFrame.payload, captured)

        var delRecord = PulseAudioTagWriter()
        delRecord.writeU32(PulseAudioCommand.deleteRecordStream.rawValue)
        delRecord.writeU32(10)
        delRecord.writeU32(recordChannel)
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: delRecord.data), to: fd)
        let delRecordReply = try receiveFrame(from: fd, buffer: &readBuffer)
        reader = PulseAudioTagReader(delRecordReply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try reader.readU32(), 10)
        XCTAssertTrue(mockInput.state.withLock { $0.closed })
    }

    func testCreateRecordStreamReturnsAccessErrorWhenMicrophonePermissionDenied() throws {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("macha-pa-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketURL = dir.appendingPathComponent("pulse.sock")
        let snapshot = HostAudioDeviceSnapshot(devices: [
            HostAudioDeviceInfo(
                uid: "BuiltInMic", name: "MacBook Pro Microphone", hasInput: true, hasOutput: false,
                isDefaultInput: true)
        ])
        let bridge = PulseAudioBridge(
            socketURL: socketURL,
            enumerateAudio: { snapshot },
            outputBackend: MockOutputBackend(),
            inputBackend: MockInputBackend(denyPermission: true)
        )
        try bridge.start()
        defer { bridge.stop() }

        let fd = try connectUnixSocket(at: socketURL.path)
        defer { Darwin.close(fd) }
        var readBuffer = Data()

        var auth = PulseAudioTagWriter()
        auth.writeU32(PulseAudioCommand.auth.rawValue)
        auth.writeU32(1)
        auth.writeU32(32)
        auth.writeArbitrary(Data(repeating: 0, count: 256))
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: auth.data), to: fd)
        _ = try receiveFrame(from: fd, buffer: &readBuffer)

        let spec = PulseAudioSampleSpec(format: .s16le, channels: 1, rate: 16_000)
        var record = PulseAudioTagWriter()
        record.writeU32(PulseAudioCommand.createRecordStream.rawValue)
        record.writeU32(2)
        record.writeSampleSpec(spec)
        record.writeChannelMap(.defaultMap(channels: 1))
        record.writeU32(0xFFFF_FFFF)
        record.writeString(nil)
        record.writeU32(0xFFFF_FFFF)
        record.writeBool(false)
        record.writeU32(0xFFFF_FFFF)
        for _ in 0..<7 { record.writeBool(false) }
        record.writeBool(false)
        record.writeBool(false)
        record.writeProplist([:])
        record.writeU32(0xFFFF_FFFF)
        record.writeBool(false)
        record.writeBool(false)
        record.writeBool(false)
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: record.data), to: fd)

        let reply = try receiveFrame(from: fd, buffer: &readBuffer)
        var reader = PulseAudioTagReader(reply.payload)
        XCTAssertEqual(try reader.readU32(), PulseAudioCommand.error.rawValue)
        XCTAssertEqual(try reader.readU32(), 2)
        XCTAssertEqual(try reader.readU32(), PulseAudioErrorCode.access.rawValue)
    }

    func testSlowRecordStreamOpenDoesNotBlockOtherClients() throws {
        final class BlockingInputBackend: AudioInputBackend, @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            func openInputStream(
                deviceUID: String?,
                sampleSpec: PulseAudioSampleSpec,
                corked: Bool,
                onData: @escaping @Sendable (Data) -> Void
            ) throws -> any AudioInputStream {
                entered.signal()
                _ = release.wait(timeout: .now() + .seconds(5))
                throw HostAudioCaptureError.permissionDenied
            }
        }

        let directory = URL(fileURLWithPath: "/tmp/macha-pa-a-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let socketURL = directory.appendingPathComponent("pulse.sock")
        let blockingBackend = BlockingInputBackend()
        let bridge = PulseAudioBridge(
            socketURL: socketURL,
            enumerateAudio: { HostAudioDeviceSnapshot(devices: []) },
            outputBackend: MockOutputBackend(),
            inputBackend: blockingBackend
        )
        try bridge.start()
        defer {
            blockingBackend.release.signal()
            bridge.stop()
        }

        let fd1 = try connectUnixSocket(at: socketURL.path)
        defer { Darwin.close(fd1) }
        var buf1 = Data()

        // Authenticate client 1
        var auth1 = PulseAudioTagWriter()
        auth1.writeU32(PulseAudioCommand.auth.rawValue)
        auth1.writeU32(1)
        auth1.writeU32(32)
        auth1.writeArbitrary(Data(repeating: 0, count: 16))
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: auth1.data), to: fd1)
        _ = try receiveFrame(from: fd1, buffer: &buf1)

        // Start a record stream on client 1 (blocks inside BlockingInputBackend)
        var record = PulseAudioTagWriter()
        record.writeU32(PulseAudioCommand.createRecordStream.rawValue)
        record.writeU32(2)
        record.writeSampleSpec(PulseAudioSampleSpec(format: .s16le, channels: 1, rate: 16_000))
        record.writeChannelMap(.defaultMap(channels: 1))
        record.writeU32(0xFFFF_FFFF)
        record.writeString(nil)
        record.writeU32(0xFFFF_FFFF)
        record.writeBool(false)
        record.writeU32(0xFFFF_FFFF)
        for _ in 0..<7 { record.writeBool(false) }
        record.writeBool(false)
        record.writeBool(false)
        record.writeProplist([:])
        record.writeU32(0xFFFF_FFFF)
        record.writeBool(false)
        record.writeBool(false)
        record.writeBool(false)
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: record.data), to: fd1)

        XCTAssertEqual(blockingBackend.entered.wait(timeout: .now() + .seconds(2)), .success)

        // Client 2 must still be able to connect and get a server-info reply while client 1 is blocked.
        let fd2 = try connectUnixSocket(at: socketURL.path)
        defer { Darwin.close(fd2) }
        var buf2 = Data()

        var auth2 = PulseAudioTagWriter()
        auth2.writeU32(PulseAudioCommand.auth.rawValue)
        auth2.writeU32(10)
        auth2.writeU32(32)
        auth2.writeArbitrary(Data(repeating: 0, count: 16))
        try sendFrame(PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: auth2.data), to: fd2)
        let auth2Reply = try receiveFrame(from: fd2, buffer: &buf2)
        var auth2Reader = PulseAudioTagReader(auth2Reply.payload)
        XCTAssertEqual(try auth2Reader.readU32(), PulseAudioCommand.reply.rawValue)
        XCTAssertEqual(try auth2Reader.readU32(), 10)

        blockingBackend.release.signal()
        let reply1 = try receiveFrame(from: fd1, buffer: &buf1)
        var reader1 = PulseAudioTagReader(reply1.payload)
        XCTAssertEqual(try reader1.readU32(), PulseAudioCommand.error.rawValue)
        XCTAssertEqual(try reader1.readU32(), 2)
    }

    func testOversizedFrameClosesClientConnection() throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-pa-l-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let socketURL = directory.appendingPathComponent("pulse.sock")
        let bridge = PulseAudioBridge(
            socketURL: socketURL,
            enumerateAudio: { HostAudioDeviceSnapshot(devices: []) },
            outputBackend: MockOutputBackend(),
            inputBackend: MockInputBackend()
        )
        try bridge.start()
        defer { bridge.stop() }

        let fd = try connectUnixSocket(at: socketURL.path)
        defer { Darwin.close(fd) }

        // 20-byte PulseAudio header with length = maxPayloadLength + 1
        var badHeader = Data()
        var length = (PulseAudioFrame.maxPayloadLength + 1).bigEndian
        var channel = PulseAudioFrame.commandChannel.bigEndian
        var zero32: UInt32 = 0
        withUnsafeBytes(of: &length) { badHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &channel) { badHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &zero32) { badHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &zero32) { badHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &zero32) { badHeader.append(contentsOf: $0) }

        _ = badHeader.withUnsafeBytes { raw in
            Darwin.write(fd, raw.baseAddress!, badHeader.count)
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        XCTAssertGreaterThan(poll(&pfd, 1, 2000), 0)
        var byte: UInt8 = 0
        let n = Darwin.read(fd, &byte, 1)
        XCTAssertEqual(n, 0, "Expected bridge to close connection on oversized frame header")
    }

    private func connectUnixSocket(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                _ = path.withCString { strncpy(dst, $0, maxLen - 1) }
            }
        }
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                Darwin.connect(fd, sockAddr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(result, 0, "connect failed with errno \(errno)")
        return fd
    }

    private func sendFrame(_ frame: PulseAudioFrame, to fd: Int32) throws {
        let data = frame.encode()
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n <= 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += n
            }
        }
    }

    private func receiveFrame(from fd: Int32, buffer: inout Data) throws -> PulseAudioFrame {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let frame = try PulseAudioFrame.decode(from: &buffer) {
                return frame
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 2000)
            if ready <= 0 {
                throw NSError(
                    domain: "PulseAudioBridgeTests", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for PulseAudio frame"])
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}
