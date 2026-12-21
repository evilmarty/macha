import Darwin
import Foundation
import os

enum PulseAudioConfigFiles {
    static let guestSocketPath = "/run/audio/pulse.sock"
    static let guestPulseClientConfPath = "/etc/pulse/client.conf"
    static let guestAsoundConfPath = "/etc/asound.conf"

    static func pulseClientConf(defaultSink: String?, defaultSource: String?) -> String {
        var lines = [
            "default-server = unix:\(guestSocketPath)",
            "autospawn = no",
            "enable-shm = no"
        ]
        if let defaultSink, !defaultSink.isEmpty {
            lines.append("default-sink = \(defaultSink)")
        }
        if let defaultSource, !defaultSource.isEmpty {
            lines.append("default-source = \(defaultSource)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func asoundConf() -> String {
        """
        pcm.!default {
          type pulse
          fallback "sysdefault"
          hint {
            show on
            description "Default ALSA Output (currently PulseAudio Sound Server)"
          }
        }
        ctl.!default {
          type pulse
          fallback "sysdefault"
        }
        """ + "\n"
    }
}

enum PulseAudioBridgeError: LocalizedError, Sendable {
    case socketPathTooLong(String)
    case socketCreationFailed(Int32)
    case bindFailed(String, Int32)
    case listenFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            "PulseAudio socket path exceeds Unix domain socket limit: \(path)."
        case .socketCreationFailed(let code):
            "Failed to create PulseAudio socket: \(String(cString: strerror(code)))."
        case .bindFailed(let path, let code):
            "Failed to bind PulseAudio socket at \(path): \(String(cString: strerror(code)))."
        case .listenFailed(let code):
            "Failed to listen on PulseAudio socket: \(String(cString: strerror(code)))."
        }
    }
}

final class PulseAudioBridge: @unchecked Sendable {
    private static let maxProtocolVersion: UInt32 = 32
    private static let invalidIndex: UInt32 = 0xFFFF_FFFF

    private let socketURL: URL
    private let defaultSinkProfile: String?
    private let defaultSourceProfile: String?
    private let enumerateAudio: @Sendable () -> HostAudioDeviceSnapshot
    private let outputBackend: any AudioOutputBackend
    private let inputBackend: any AudioInputBackend
    private let queue = DispatchQueue(label: "macha.pulseaudio.bridge")

    private struct ServerState {
        var listenFD: Int32 = -1
        var acceptSource: DispatchSourceRead?
        var clients: [UInt32: ClientSession] = [:]
        var nextClientID: UInt32 = 1
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(initialState: ServerState())

    init(
        socketURL: URL,
        defaultSinkProfile: String? = nil,
        defaultSourceProfile: String? = nil,
        enumerateAudio: @escaping @Sendable () -> HostAudioDeviceSnapshot = { HostAudioDevices.discover() },
        outputBackend: any AudioOutputBackend = CoreAudioOutputBackend(),
        inputBackend: any AudioInputBackend = CoreAudioInputBackend()
    ) {
        self.socketURL = socketURL
        self.defaultSinkProfile = defaultSinkProfile
        self.defaultSourceProfile = defaultSourceProfile
        self.enumerateAudio = enumerateAudio
        self.outputBackend = outputBackend
        self.inputBackend = inputBackend
    }

    deinit {
        stop()
    }

    func start() throws {
        let path = socketURL.path
        var addr = sockaddr_un()
        let maxPathLength = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxPathLength else {
            throw PulseAudioBridgeError.socketPathTooLong(path)
        }

        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PulseAudioBridgeError.socketCreationFailed(errno)
        }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxPathLength) { dst in
                _ = path.withCString { src in
                    strncpy(dst, src, maxPathLength - 1)
                }
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                Darwin.bind(fd, sockAddr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw PulseAudioBridgeError.bindFailed(path, code)
        }

        _ = chmod(path, 0o600)

        guard Darwin.listen(fd, 16) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw PulseAudioBridgeError.listenFailed(code)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        state.withLock { s in
            s.listenFD = fd
            s.acceptSource = source
            s.stopped = false
        }
        source.resume()
    }

    func stop() {
        let (acceptSource, clients): (DispatchSourceRead?, [ClientSession]) = state.withLock { s in
            if s.stopped { return (nil, []) }
            s.stopped = true
            let src = s.acceptSource
            s.acceptSource = nil
            s.listenFD = -1
            let active = Array(s.clients.values)
            s.clients.removeAll()
            return (src, active)
        }
        acceptSource?.cancel()
        for client in clients {
            client.close()
        }
        unlink(socketURL.path)
    }

    private func acceptPendingConnections() {
        while true {
            let listenFD = state.withLock { $0.listenFD }
            guard listenFD >= 0 else { return }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                return
            }
            var one: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
            }

            let clientID = state.withLock { s -> UInt32 in
                let id = s.nextClientID
                s.nextClientID &+= 1
                return id
            }
            let session = ClientSession(
                id: clientID,
                fd: clientFD,
                queue: queue,
                defaultSinkProfile: defaultSinkProfile,
                defaultSourceProfile: defaultSourceProfile,
                enumerateAudio: enumerateAudio,
                outputBackend: outputBackend,
                inputBackend: inputBackend,
                onClose: { [weak self] id in
                    self?.state.withLock { _ = $0.clients.removeValue(forKey: id) }
                }
            )
            let shouldStart = state.withLock { s -> Bool in
                guard !s.stopped else { return false }
                s.clients[clientID] = session
                return true
            }
            if shouldStart {
                session.start()
            } else {
                session.close()
            }
        }
    }
}

private final class ClientSession: @unchecked Sendable {
    private static let maxProtocolVersion: UInt32 = 32
    private static let invalidIndex: UInt32 = 0xFFFF_FFFF
    private static let maxReadBufferBytes = PulseAudioFrame.descriptorLength + Int(PulseAudioFrame.maxPayloadLength)

    private final class PlaybackStreamState: @unchecked Sendable {
        let channel: UInt32
        let sinkInputIndex: UInt32
        let sampleSpec: PulseAudioSampleSpec
        let channelMap: PulseAudioChannelMap
        let sinkIndex: UInt32
        let sinkName: String
        let stream: any AudioOutputStream
        var corked: Bool
        var volume: PulseAudioCVolume
        var muted: Bool
        var writeIndex: Int64 = 0
        var readIndex: Int64 = 0
        var playingFor: UInt64 = 0
        var tlength: UInt32
        var maxlength: UInt32
        var prebuf: UInt32
        var minreq: UInt32

        init(
            channel: UInt32,
            sinkInputIndex: UInt32,
            sampleSpec: PulseAudioSampleSpec,
            channelMap: PulseAudioChannelMap,
            sinkIndex: UInt32,
            sinkName: String,
            stream: any AudioOutputStream,
            corked: Bool,
            volume: PulseAudioCVolume,
            muted: Bool,
            tlength: UInt32,
            maxlength: UInt32,
            prebuf: UInt32,
            minreq: UInt32
        ) {
            self.channel = channel
            self.sinkInputIndex = sinkInputIndex
            self.sampleSpec = sampleSpec
            self.channelMap = channelMap
            self.sinkIndex = sinkIndex
            self.sinkName = sinkName
            self.stream = stream
            self.corked = corked
            self.volume = volume
            self.muted = muted
            self.tlength = tlength
            self.maxlength = maxlength
            self.prebuf = prebuf
            self.minreq = minreq
        }
    }

    private final class RecordStreamState: @unchecked Sendable {
        let channel: UInt32
        let sourceOutputIndex: UInt32
        let sampleSpec: PulseAudioSampleSpec
        let channelMap: PulseAudioChannelMap
        let sourceIndex: UInt32
        let sourceName: String
        let stream: any AudioInputStream
        var corked: Bool
        var writeIndex: Int64 = 0
        var readIndex: Int64 = 0
        var maxlength: UInt32
        var fragsize: UInt32

        init(
            channel: UInt32,
            sourceOutputIndex: UInt32,
            sampleSpec: PulseAudioSampleSpec,
            channelMap: PulseAudioChannelMap,
            sourceIndex: UInt32,
            sourceName: String,
            stream: any AudioInputStream,
            corked: Bool,
            maxlength: UInt32,
            fragsize: UInt32
        ) {
            self.channel = channel
            self.sourceOutputIndex = sourceOutputIndex
            self.sampleSpec = sampleSpec
            self.channelMap = channelMap
            self.sourceIndex = sourceIndex
            self.sourceName = sourceName
            self.stream = stream
            self.corked = corked
            self.maxlength = maxlength
            self.fragsize = fragsize
        }
    }

    private let id: UInt32
    private let fd: Int32
    private let queue: DispatchQueue
    private let defaultSinkProfile: String?
    private let defaultSourceProfile: String?
    private let enumerateAudio: @Sendable () -> HostAudioDeviceSnapshot
    private let outputBackend: any AudioOutputBackend
    private let inputBackend: any AudioInputBackend
    private let onClose: @Sendable (UInt32) -> Void

    private var readSource: DispatchSourceRead?
    private var readBuffer = Data()
    private var writeLock = OSAllocatedUnfairLock(initialState: false) // closed flag
    private var protocolVersion: UInt32 = 32
    private var nextChannel: UInt32 = 0
    private var nextSinkInputIndex: UInt32 = 1
    private var nextSourceOutputIndex: UInt32 = 1
    private var playbackStreams: [UInt32: PlaybackStreamState] = [:]
    private var recordStreams: [UInt32: RecordStreamState] = [:]
    private var closed = false

    init(
        id: UInt32,
        fd: Int32,
        queue: DispatchQueue,
        defaultSinkProfile: String?,
        defaultSourceProfile: String?,
        enumerateAudio: @escaping @Sendable () -> HostAudioDeviceSnapshot,
        outputBackend: any AudioOutputBackend,
        inputBackend: any AudioInputBackend,
        onClose: @escaping @Sendable (UInt32) -> Void
    ) {
        self.id = id
        self.fd = fd
        self.queue = queue
        self.defaultSinkProfile = defaultSinkProfile
        self.defaultSourceProfile = defaultSourceProfile
        self.enumerateAudio = enumerateAudio
        self.outputBackend = outputBackend
        self.inputBackend = inputBackend
        self.onClose = onClose
    }

    func start() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.handleReadable()
        }
        source.setCancelHandler { [fd] in
            Darwin.close(fd)
        }
        self.readSource = source
        source.resume()
    }

    func close() {
        let shouldClose = writeLock.withLock { isClosed -> Bool in
            if isClosed { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            for stream in playbackStreams.values {
                stream.stream.close()
            }
            playbackStreams.removeAll()
            for stream in recordStreams.values {
                stream.stream.close()
            }
            recordStreams.removeAll()
            if let readSource {
                self.readSource = nil
                readSource.cancel()
            } else {
                Darwin.close(fd)
            }
            onClose(id)
        }
    }

    private func handleReadable() {
        guard !closed else { return }
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                readBuffer.append(contentsOf: chunk[0..<count])
                if readBuffer.count > Self.maxReadBufferBytes {
                    close()
                    return
                }
            } else if count == 0 {
                close()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                close()
                return
            }
        }

        do {
            while let frame = try PulseAudioFrame.decode(from: &readBuffer) {
                handleFrame(frame)
                if closed { return }
            }
        } catch {
            close()
        }
    }

    private func handleFrame(_ frame: PulseAudioFrame) {
        if frame.channel == PulseAudioFrame.commandChannel {
            handleCommand(frame.payload)
        } else if let streamState = playbackStreams[frame.channel] {
            guard !frame.payload.isEmpty else { return }
            streamState.writeIndex += Int64(frame.payload.count)
            streamState.stream.enqueue(frame.payload)
        }
    }

    private func handleCommand(_ payload: Data) {
        var reader = PulseAudioTagReader(payload)
        guard let rawCommand = try? reader.readU32(),
              let tag = try? reader.readU32() else {
            close()
            return
        }
        guard let command = PulseAudioCommand(rawValue: rawCommand) else {
            sendError(tag: tag, code: .notSupported)
            return
        }

        do {
            switch command {
            case .auth:
                try handleAuth(tag: tag, reader: &reader)
            case .setClientName:
                try handleSetClientName(tag: tag, reader: &reader)
            case .getServerInfo:
                handleGetServerInfo(tag: tag)
            case .getSinkInfo:
                try handleGetSinkInfo(tag: tag, reader: &reader)
            case .getSinkInfoList:
                handleGetSinkInfoList(tag: tag)
            case .getSourceInfo:
                try handleGetSourceInfo(tag: tag, reader: &reader)
            case .getSourceInfoList:
                handleGetSourceInfoList(tag: tag)
            case .lookupSink:
                try handleLookupSink(tag: tag, reader: &reader)
            case .lookupSource:
                try handleLookupSource(tag: tag, reader: &reader)
            case .createPlaybackStream:
                try handleCreatePlaybackStream(tag: tag, reader: &reader)
            case .deletePlaybackStream:
                try handleDeletePlaybackStream(tag: tag, reader: &reader)
            case .corkPlaybackStream:
                try handleCorkPlaybackStream(tag: tag, reader: &reader)
            case .flushPlaybackStream:
                try handleFlushPlaybackStream(tag: tag, reader: &reader)
            case .drainPlaybackStream:
                try handleDrainPlaybackStream(tag: tag, reader: &reader)
            case .prebufPlaybackStream, .triggerPlaybackStream:
                _ = try reader.readU32()
                sendEmptyReply(tag: tag)
            case .getPlaybackLatency:
                try handleGetPlaybackLatency(tag: tag, reader: &reader)
            case .setPlaybackStreamName:
                _ = try reader.readU32()
                _ = try reader.readString()
                sendEmptyReply(tag: tag)
            case .updatePlaybackStreamProplist:
                _ = try reader.readU32()
                _ = try reader.readU32()
                _ = try reader.readProplist()
                sendEmptyReply(tag: tag)
            case .setPlaybackStreamBufferAttr:
                try handleSetPlaybackStreamBufferAttr(tag: tag, reader: &reader)
            case .setSinkInputVolume:
                try handleSetSinkInputVolume(tag: tag, reader: &reader)
            case .setSinkInputMute:
                try handleSetSinkInputMute(tag: tag, reader: &reader)
            case .subscribe:
                _ = try reader.readU32()
                sendEmptyReply(tag: tag)
            case .stat:
                var writer = replyWriter(tag: tag)
                writer.writeU32(0) // memblock count
                writer.writeU32(0) // memblock size
                writer.writeU32(0) // total memblock count
                writer.writeU32(0) // total memblock size
                writer.writeU32(0) // scache size
                sendCommand(writer.data)
            case .createRecordStream:
                try handleCreateRecordStream(tag: tag, reader: &reader)
            case .deleteRecordStream:
                try handleDeleteRecordStream(tag: tag, reader: &reader)
            case .corkRecordStream:
                try handleCorkRecordStream(tag: tag, reader: &reader)
            case .flushRecordStream:
                try handleFlushRecordStream(tag: tag, reader: &reader)
            case .getRecordLatency:
                try handleGetRecordLatency(tag: tag, reader: &reader)
            case .setRecordStreamName:
                _ = try reader.readU32()
                _ = try reader.readString()
                sendEmptyReply(tag: tag)
            case .updateRecordStreamProplist:
                _ = try reader.readU32()
                _ = try reader.readU32()
                _ = try reader.readProplist()
                sendEmptyReply(tag: tag)
            case .setRecordStreamBufferAttr:
                try handleSetRecordStreamBufferAttr(tag: tag, reader: &reader)
            case .exit:
                sendEmptyReply(tag: tag)
                close()
            default:
                sendError(tag: tag, code: .notSupported)
            }
        } catch {
            sendError(tag: tag, code: .protocol)
        }
    }

    // MARK: - Handshake & Introspection

    private func handleAuth(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let clientVersionAndFlags = try reader.readU32()
        _ = try reader.readArbitrary() // cookie
        let clientVersion = clientVersionAndFlags & 0xFFFF
        protocolVersion = min(max(clientVersion, 8), Self.maxProtocolVersion)
        var writer = replyWriter(tag: tag)
        // Clear SHM and MEMFD flags so the client streams inline frames over the socket.
        writer.writeU32(protocolVersion)
        sendCommand(writer.data)
    }

    private func handleSetClientName(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        if protocolVersion >= 13 {
            _ = try reader.readProplist()
            var writer = replyWriter(tag: tag)
            writer.writeU32(id)
            sendCommand(writer.data)
        } else {
            _ = try reader.readString()
            sendEmptyReply(tag: tag)
        }
    }

    private func handleGetServerInfo(tag: UInt32) {
        let snapshot = enumerateAudio()
        let defaultSink = resolveDefaultSink(in: snapshot)?.profileName
        let defaultSource = resolveDefaultSource(in: snapshot)?.profileName

        var writer = replyWriter(tag: tag)
        writer.writeString("pulseaudio")
        writer.writeString("16.1")
        writer.writeString("macha")
        writer.writeString("macha")
        writer.writeSampleSpec(.defaultOutput)
        writer.writeString(defaultSink)
        writer.writeString(defaultSource)
        writer.writeU32(0x4D41_4348)
        if protocolVersion >= 15 {
            writer.writeChannelMap(.defaultMap(channels: 2))
        }
        sendCommand(writer.data)
    }

    private func handleGetSinkInfo(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let index = try reader.readU32()
        let name = try reader.readString()
        let snapshot = enumerateAudio()
        guard let (sinkIndex, endpoint) = findSink(index: index, name: name, in: snapshot) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        var writer = replyWriter(tag: tag)
        writeSinkInfo(index: sinkIndex, endpoint: endpoint, into: &writer)
        sendCommand(writer.data)
    }

    private func handleGetSinkInfoList(tag: UInt32) {
        let snapshot = enumerateAudio()
        var writer = replyWriter(tag: tag)
        for (offset, endpoint) in snapshot.outputEndpoints.enumerated() {
            writeSinkInfo(index: UInt32(offset), endpoint: endpoint, into: &writer)
        }
        sendCommand(writer.data)
    }

    private func handleGetSourceInfo(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let index = try reader.readU32()
        let name = try reader.readString()
        let snapshot = enumerateAudio()
        guard let (sourceIndex, endpoint) = findSource(index: index, name: name, in: snapshot) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        var writer = replyWriter(tag: tag)
        writeSourceInfo(index: sourceIndex, endpoint: endpoint, into: &writer)
        sendCommand(writer.data)
    }

    private func handleGetSourceInfoList(tag: UInt32) {
        let snapshot = enumerateAudio()
        var writer = replyWriter(tag: tag)
        for (offset, endpoint) in snapshot.inputEndpoints.enumerated() {
            writeSourceInfo(index: UInt32(offset), endpoint: endpoint, into: &writer)
        }
        sendCommand(writer.data)
    }

    private func handleLookupSink(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let name = try reader.readString()
        let snapshot = enumerateAudio()
        guard let (index, _) = findSink(index: Self.invalidIndex, name: name, in: snapshot) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        var writer = replyWriter(tag: tag)
        writer.writeU32(index)
        sendCommand(writer.data)
    }

    private func handleLookupSource(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let name = try reader.readString()
        let snapshot = enumerateAudio()
        guard let (index, _) = findSource(index: Self.invalidIndex, name: name, in: snapshot) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        var writer = replyWriter(tag: tag)
        writer.writeU32(index)
        sendCommand(writer.data)
    }

    // MARK: - Playback Stream Lifecycle

    private func handleCreatePlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let sampleSpec = try reader.readSampleSpec()
        let channelMap = try reader.readChannelMap()
        let requestedSinkIndex = try reader.readU32()
        let requestedSinkName = try reader.readString()
        let requestedMaxLength = try reader.readU32()
        let corked = try reader.readBool()
        let requestedTLength = try reader.readU32()
        let requestedPrebuf = try reader.readU32()
        let requestedMinreq = try reader.readU32()
        _ = try reader.readU32() // syncid
        let volume = try reader.readCVolume()

        var muted = false
        if protocolVersion >= 12 {
            _ = try reader.readBool() // no_remap
            _ = try reader.readBool() // no_remix
            _ = try reader.readBool() // fix_format
            _ = try reader.readBool() // fix_rate
            _ = try reader.readBool() // fix_channels
            _ = try reader.readBool() // no_move
            _ = try reader.readBool() // variable_rate
        }
        if protocolVersion >= 13 {
            muted = try reader.readBool()
            _ = try reader.readBool() // adjust_latency
            _ = try reader.readProplist()
        }
        if protocolVersion >= 14 {
            _ = try reader.readBool() // volume_set
            _ = try reader.readBool() // early_requests
        }
        if protocolVersion >= 15 {
            _ = try reader.readBool() // muted_set
            _ = try reader.readBool() // dont_inhibit_auto_suspend
            _ = try reader.readBool() // fail_on_suspend
        }
        if protocolVersion >= 17 {
            _ = try reader.readBool() // relative_volume
        }
        if protocolVersion >= 18 {
            _ = try reader.readBool() // passthrough
        }
        if protocolVersion >= 21 && !reader.isAtEnd {
            let formatCount = Int(try reader.readU8())
            for _ in 0..<formatCount {
                _ = try reader.readFormatInfo()
            }
        }

        guard sampleSpec.isValid else {
            sendError(tag: tag, code: .invalid)
            return
        }

        let snapshot = enumerateAudio()
        let resolvedSink = findSink(index: requestedSinkIndex, name: requestedSinkName, in: snapshot)
            ?? resolveDefaultSinkWithIndex(in: snapshot)
        let sinkIndex = resolvedSink?.0 ?? 0
        let sinkName = resolvedSink?.1.profileName ?? "macha_output.default"
        let deviceUID = resolvedSink?.1.device.uid

        let channel = nextChannel
        nextChannel &+= 1
        let sinkInputIndex = nextSinkInputIndex
        nextSinkInputIndex &+= 1

        let frameSize = UInt32(max(1, sampleSpec.frameSize))
        let bytesPerSec = UInt32(max(sampleSpec.frameSize, sampleSpec.bytesPerSecond))
        let defaultTLength = alignToFrame(max(frameSize * 256, bytesPerSec / 10), frameSize: frameSize)
        let tlength = requestedTLength == Self.invalidIndex
            ? defaultTLength
            : alignToFrame(max(frameSize * 64, min(requestedTLength, 2 * 1024 * 1024)), frameSize: frameSize)
        let maxlength = requestedMaxLength == Self.invalidIndex
            ? max(tlength * 2, 1024 * 1024)
            : max(tlength, min(requestedMaxLength, 4 * 1024 * 1024))
        let minreq = requestedMinreq == Self.invalidIndex
            ? alignToFrame(max(frameSize * 32, tlength / 4), frameSize: frameSize)
            : alignToFrame(max(frameSize, min(requestedMinreq, tlength)), frameSize: frameSize)
        let prebuf = requestedPrebuf == Self.invalidIndex
            ? max(tlength - minreq, frameSize)
            : min(requestedPrebuf, tlength)

        let outputStream: any AudioOutputStream
        do {
            outputStream = try outputBackend.openOutputStream(
                deviceUID: deviceUID,
                sampleSpec: sampleSpec,
                corked: corked,
                onConsumed: { [weak self] consumedBytes in
                    self?.queue.async { [weak self] in
                        self?.handleBytesConsumed(channel: channel, count: consumedBytes)
                    }
                }
            )
        } catch {
            sendError(tag: tag, code: .internal)
            return
        }
        outputStream.setVolume(volume.linearGain, muted: muted)

        let streamState = PlaybackStreamState(
            channel: channel,
            sinkInputIndex: sinkInputIndex,
            sampleSpec: sampleSpec,
            channelMap: channelMap,
            sinkIndex: sinkIndex,
            sinkName: sinkName,
            stream: outputStream,
            corked: corked,
            volume: volume,
            muted: muted,
            tlength: tlength,
            maxlength: maxlength,
            prebuf: prebuf,
            minreq: minreq
        )
        playbackStreams[channel] = streamState

        var writer = replyWriter(tag: tag)
        writer.writeU32(channel)
        writer.writeU32(sinkInputIndex)
        writer.writeU32(tlength) // missing bytes requested immediately
        if protocolVersion >= 9 {
            writer.writeU32(maxlength)
            writer.writeU32(tlength)
            writer.writeU32(prebuf)
            writer.writeU32(minreq)
        }
        if protocolVersion >= 12 {
            writer.writeSampleSpec(sampleSpec)
            writer.writeChannelMap(channelMap)
            writer.writeU32(sinkIndex)
            writer.writeString(sinkName)
            writer.writeBool(false) // sink_suspended
        }
        if protocolVersion >= 13 {
            writer.writeUsec(20_000) // configured_sink_latency
        }
        if protocolVersion >= 21 {
            writer.writeFormatInfo(.pcm)
        }
        sendCommand(writer.data)

        if !corked && protocolVersion >= 15 {
            sendStarted(channel: channel)
        }
    }

    private func handleDeletePlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        guard let streamState = playbackStreams.removeValue(forKey: channel) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.stream.close()
        sendEmptyReply(tag: tag)
    }

    private func handleCorkPlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        let corked = try reader.readBool()
        guard let streamState = playbackStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        let wasCorked = streamState.corked
        streamState.corked = corked
        streamState.stream.setCorked(corked)
        sendEmptyReply(tag: tag)
        if wasCorked && !corked && protocolVersion >= 15 {
            sendStarted(channel: channel)
        }
    }

    private func handleFlushPlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        guard let streamState = playbackStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.stream.flush()
        streamState.readIndex = streamState.writeIndex
        sendEmptyReply(tag: tag)
        sendRequest(channel: channel, length: streamState.tlength)
    }

    private func handleDrainPlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        guard let streamState = playbackStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.stream.drain { [weak self] in
            self?.queue.async { [weak self] in
                self?.sendEmptyReply(tag: tag)
            }
        }
    }

    private func handleGetPlaybackLatency(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        let clientTime = try reader.readTimeval()
        guard let streamState = playbackStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        let buffered = streamState.stream.bufferedBytes()
        let bytesPerSec = max(1, streamState.sampleSpec.bytesPerSecond)
        let sinkUsec = UInt64((Double(buffered) / Double(bytesPerSec)) * 1_000_000.0)
        var writer = replyWriter(tag: tag)
        writer.writeUsec(sinkUsec)
        writer.writeUsec(0) // source_usec
        writer.writeBool(!streamState.corked)
        writer.writeTimeval(clientTime)
        writer.writeTimeval(.now())
        writer.writeS64(streamState.writeIndex)
        writer.writeS64(streamState.readIndex)
        if protocolVersion >= 13 {
            writer.writeU64(0) // underrun_for
            writer.writeU64(streamState.playingFor)
        }
        sendCommand(writer.data)
    }

    private func handleSetPlaybackStreamBufferAttr(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        let maxlength = try reader.readU32()
        let tlength = try reader.readU32()
        let prebuf = try reader.readU32()
        let minreq = try reader.readU32()
        if protocolVersion >= 13 && !reader.isAtEnd {
            _ = try reader.readBool() // adjust_latency
        }
        guard let streamState = playbackStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        if maxlength != Self.invalidIndex { streamState.maxlength = maxlength }
        if tlength != Self.invalidIndex { streamState.tlength = tlength }
        if prebuf != Self.invalidIndex { streamState.prebuf = prebuf }
        if minreq != Self.invalidIndex { streamState.minreq = minreq }

        var writer = replyWriter(tag: tag)
        writer.writeU32(streamState.maxlength)
        writer.writeU32(streamState.tlength)
        writer.writeU32(streamState.prebuf)
        writer.writeU32(streamState.minreq)
        if protocolVersion >= 13 {
            writer.writeUsec(20_000)
        }
        sendCommand(writer.data)
    }

    private func handleSetSinkInputVolume(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let index = try reader.readU32()
        let volume = try reader.readCVolume()
        guard let streamState = playbackStreams.values.first(where: { $0.sinkInputIndex == index }) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.volume = volume
        streamState.stream.setVolume(volume.linearGain, muted: streamState.muted)
        sendEmptyReply(tag: tag)
    }

    private func handleSetSinkInputMute(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let index = try reader.readU32()
        let muted = try reader.readBool()
        guard let streamState = playbackStreams.values.first(where: { $0.sinkInputIndex == index }) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.muted = muted
        streamState.stream.setVolume(streamState.volume.linearGain, muted: muted)
        sendEmptyReply(tag: tag)
    }

    private func handleBytesConsumed(channel: UInt32, count: Int) {
        guard !closed, let streamState = playbackStreams[channel], count > 0 else { return }
        streamState.readIndex += Int64(count)
        streamState.playingFor += UInt64(count)
        sendRequest(channel: channel, length: UInt32(clamping: count))
    }

    // MARK: - Record Stream Lifecycle

    private func handleCreateRecordStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let sampleSpec = try reader.readSampleSpec()
        let channelMap = try reader.readChannelMap()
        let requestedSourceIndex = try reader.readU32()
        let requestedSourceName = try reader.readString()
        let requestedMaxLength = try reader.readU32()
        let corked = try reader.readBool()
        let requestedFragsize = try reader.readU32()

        if protocolVersion >= 12 {
            _ = try reader.readBool() // no_remap
            _ = try reader.readBool() // no_remix
            _ = try reader.readBool() // fix_format
            _ = try reader.readBool() // fix_rate
            _ = try reader.readBool() // fix_channels
            _ = try reader.readBool() // no_move
            _ = try reader.readBool() // variable_rate
        }
        if protocolVersion >= 13 {
            _ = try reader.readBool() // peak_detect
            _ = try reader.readBool() // adjust_latency
            _ = try reader.readProplist()
            _ = try reader.readU32() // direct_on_input
        }
        if protocolVersion >= 14 {
            _ = try reader.readBool() // early_requests
        }
        if protocolVersion >= 15 {
            _ = try reader.readBool() // dont_inhibit_auto_suspend
            _ = try reader.readBool() // fail_on_suspend
        }
        if protocolVersion >= 22 && !reader.isAtEnd {
            let formatCount = Int(try reader.readU8())
            for _ in 0..<formatCount {
                _ = try reader.readFormatInfo()
            }
            if !reader.isAtEnd {
                _ = try reader.readCVolume() // volume
                _ = try reader.readBool() // muted
                _ = try reader.readBool() // volume_set
                _ = try reader.readBool() // muted_set
                _ = try reader.readBool() // relative_volume
                _ = try reader.readBool() // passthrough
            }
        }

        guard sampleSpec.isValid else {
            sendError(tag: tag, code: .invalid)
            return
        }

        let snapshot = enumerateAudio()
        let resolvedSource = findSource(index: requestedSourceIndex, name: requestedSourceName, in: snapshot)
        let sourceIndex = resolvedSource?.0 ?? 0
        let sourceName = resolvedSource?.1.profileName ?? "macha_input.default"
        let deviceUID = resolvedSource?.1.device.uid

        let channel = nextChannel
        nextChannel &+= 1
        let sourceOutputIndex = nextSourceOutputIndex
        nextSourceOutputIndex &+= 1

        let frameSize = UInt32(max(1, sampleSpec.frameSize))
        let bytesPerSec = UInt32(max(sampleSpec.frameSize, sampleSpec.bytesPerSecond))
        let defaultFragsize = alignToFrame(max(frameSize * 128, bytesPerSec / 50), frameSize: frameSize)
        let fragsize = requestedFragsize == Self.invalidIndex
            ? defaultFragsize
            : alignToFrame(max(frameSize * 32, min(requestedFragsize, 1024 * 1024)), frameSize: frameSize)
        let maxlength = requestedMaxLength == Self.invalidIndex
            ? max(fragsize * 8, 1024 * 1024)
            : max(fragsize, min(requestedMaxLength, 4 * 1024 * 1024))

        let backend = inputBackend
        let sessionQueue = queue
        let protoVersion = protocolVersion
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<any AudioInputStream, Error>
            do {
                let opened = try backend.openInputStream(
                    deviceUID: deviceUID,
                    sampleSpec: sampleSpec,
                    corked: corked,
                    onData: { [weak self] pcm in
                        sessionQueue.async { [weak self] in
                            self?.handleCapturedPCM(channel: channel, data: pcm)
                        }
                    }
                )
                result = .success(opened)
            } catch {
                result = .failure(error)
            }

            sessionQueue.async { [weak self] in
                guard let self, !self.closed else {
                    if case .success(let opened) = result {
                        opened.close()
                    }
                    return
                }
                switch result {
                case .failure(HostAudioCaptureError.permissionDenied):
                    self.sendError(tag: tag, code: .access)
                case .failure:
                    self.sendError(tag: tag, code: .internal)
                case .success(let inputStream):
                    let streamState = RecordStreamState(
                        channel: channel,
                        sourceOutputIndex: sourceOutputIndex,
                        sampleSpec: sampleSpec,
                        channelMap: channelMap,
                        sourceIndex: sourceIndex,
                        sourceName: sourceName,
                        stream: inputStream,
                        corked: corked,
                        maxlength: maxlength,
                        fragsize: fragsize
                    )
                    self.recordStreams[channel] = streamState

                    var writer = self.replyWriter(tag: tag)
                    writer.writeU32(channel)
                    writer.writeU32(sourceOutputIndex)
                    if protoVersion >= 9 {
                        writer.writeU32(maxlength)
                        writer.writeU32(fragsize)
                    }
                    if protoVersion >= 12 {
                        writer.writeSampleSpec(sampleSpec)
                        writer.writeChannelMap(channelMap)
                        writer.writeU32(sourceIndex)
                        writer.writeString(sourceName)
                        writer.writeBool(false) // source_suspended
                    }
                    if protoVersion >= 13 {
                        writer.writeUsec(20_000) // configured_source_latency
                    }
                    if protoVersion >= 22 {
                        writer.writeFormatInfo(.pcm)
                    }
                    self.sendCommand(writer.data)

                    if !corked && protoVersion >= 15 {
                        self.sendStarted(channel: channel)
                    }
                }
            }
        }
    }

    private func handleDeleteRecordStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        guard let streamState = recordStreams.removeValue(forKey: channel) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.stream.close()
        sendEmptyReply(tag: tag)
    }

    private func handleCorkRecordStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        let corked = try reader.readBool()
        guard let streamState = recordStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        let wasCorked = streamState.corked
        streamState.corked = corked
        streamState.stream.setCorked(corked)
        sendEmptyReply(tag: tag)
        if wasCorked && !corked && protocolVersion >= 15 {
            sendStarted(channel: channel)
        }
    }

    private func handleFlushRecordStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        guard let streamState = recordStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.stream.flush()
        streamState.readIndex = streamState.writeIndex
        sendEmptyReply(tag: tag)
    }

    private func handleGetRecordLatency(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        let clientTime = try reader.readTimeval()
        guard let streamState = recordStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        var writer = replyWriter(tag: tag)
        writer.writeUsec(0) // monitor_usec
        writer.writeUsec(20_000) // source_usec
        writer.writeBool(!streamState.corked)
        writer.writeTimeval(clientTime)
        writer.writeTimeval(.now())
        writer.writeS64(streamState.writeIndex)
        writer.writeS64(streamState.readIndex)
        sendCommand(writer.data)
    }

    private func handleSetRecordStreamBufferAttr(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        let maxlength = try reader.readU32()
        let fragsize = try reader.readU32()
        if protocolVersion >= 13 && !reader.isAtEnd {
            _ = try reader.readBool() // adjust_latency
        }
        guard let streamState = recordStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        if maxlength != Self.invalidIndex { streamState.maxlength = maxlength }
        if fragsize != Self.invalidIndex { streamState.fragsize = fragsize }
        var writer = replyWriter(tag: tag)
        writer.writeU32(streamState.maxlength)
        writer.writeU32(streamState.fragsize)
        if protocolVersion >= 13 {
            writer.writeUsec(20_000)
        }
        sendCommand(writer.data)
    }

    private func handleCapturedPCM(channel: UInt32, data: Data) {
        guard !closed, !data.isEmpty, let streamState = recordStreams[channel], !streamState.corked else {
            return
        }
        streamState.writeIndex += Int64(data.count)
        streamState.readIndex += Int64(data.count)
        let frame = PulseAudioFrame(channel: channel, payload: data)
        writeAll(frame.encode())
    }

    // MARK: - Device Resolution & Serialization

    private func resolveDefaultSink(in snapshot: HostAudioDeviceSnapshot) -> HostAudioDeviceSnapshot.Endpoint? {
        resolveDefaultSinkWithIndex(in: snapshot)?.1
    }

    private func resolveDefaultSinkWithIndex(in snapshot: HostAudioDeviceSnapshot) -> (UInt32, HostAudioDeviceSnapshot.Endpoint)? {
        if let profile = defaultSinkProfile,
           let idx = snapshot.outputEndpoints.firstIndex(where: { $0.profileName == profile }) {
            return (UInt32(idx), snapshot.outputEndpoints[idx])
        }
        if let idx = snapshot.outputEndpoints.firstIndex(where: { $0.device.isDefaultOutput }) {
            return (UInt32(idx), snapshot.outputEndpoints[idx])
        }
        if let first = snapshot.outputEndpoints.first {
            return (0, first)
        }
        return nil
    }

    private func resolveDefaultSource(in snapshot: HostAudioDeviceSnapshot) -> HostAudioDeviceSnapshot.Endpoint? {
        if let profile = defaultSourceProfile,
           let match = snapshot.inputEndpoints.first(where: { $0.profileName == profile }) {
            return match
        }
        return snapshot.inputEndpoints.first(where: { $0.device.isDefaultInput }) ?? snapshot.inputEndpoints.first
    }

    private func findSink(index: UInt32, name: String?, in snapshot: HostAudioDeviceSnapshot) -> (UInt32, HostAudioDeviceSnapshot.Endpoint)? {
        if index != Self.invalidIndex {
            let i = Int(index)
            guard i >= 0 && i < snapshot.outputEndpoints.count else { return nil }
            return (index, snapshot.outputEndpoints[i])
        }
        if let name, !name.isEmpty, name != "@DEFAULT_SINK@" {
            if let i = snapshot.outputEndpoints.firstIndex(where: { $0.profileName == name }) {
                return (UInt32(i), snapshot.outputEndpoints[i])
            }
            return nil
        }
        return resolveDefaultSinkWithIndex(in: snapshot)
    }

    private func findSource(index: UInt32, name: String?, in snapshot: HostAudioDeviceSnapshot) -> (UInt32, HostAudioDeviceSnapshot.Endpoint)? {
        if index != Self.invalidIndex {
            let i = Int(index)
            guard i >= 0 && i < snapshot.inputEndpoints.count else { return nil }
            return (index, snapshot.inputEndpoints[i])
        }
        if let name, !name.isEmpty, name != "@DEFAULT_SOURCE@" {
            if let i = snapshot.inputEndpoints.firstIndex(where: { $0.profileName == name }) {
                return (UInt32(i), snapshot.inputEndpoints[i])
            }
            return nil
        }
        if let match = resolveDefaultSource(in: snapshot),
           let i = snapshot.inputEndpoints.firstIndex(where: { $0.profileName == match.profileName }) {
            return (UInt32(i), match)
        }
        return nil
    }

    private func writeSinkInfo(index: UInt32, endpoint: HostAudioDeviceSnapshot.Endpoint, into writer: inout PulseAudioTagWriter) {
        writer.writeU32(index)
        writer.writeString(endpoint.profileName)
        writer.writeString(endpoint.device.name)
        writer.writeSampleSpec(.defaultOutput)
        writer.writeChannelMap(.defaultMap(channels: 2))
        writer.writeU32(Self.invalidIndex) // owner_module
        writer.writeCVolume(.normal(channels: 2))
        writer.writeBool(false) // mute
        writer.writeU32(Self.invalidIndex) // monitor_source
        writer.writeString(nil) // monitor_source_name
        writer.writeUsec(0) // latency
        writer.writeString("module-macha-coreaudio.c")
        writer.writeU32(0x02) // PA_SINK_LATENCY
        if protocolVersion >= 13 {
            writer.writeProplist([:])
            writer.writeUsec(20_000)
        }
        if protocolVersion >= 15 {
            writer.writeVolume(PulseAudioCVolume.norm)
            writer.writeU32(0) // PA_SINK_RUNNING
            writer.writeU32(65537) // n_volume_steps
            writer.writeU32(Self.invalidIndex) // card
        }
        if protocolVersion >= 16 {
            writer.writeU32(0) // n_ports
            writer.writeString(nil) // active_port
        }
        if protocolVersion >= 21 {
            writer.writeU8(1) // n_formats
            writer.writeFormatInfo(.pcm)
        }
    }

    private func writeSourceInfo(index: UInt32, endpoint: HostAudioDeviceSnapshot.Endpoint, into writer: inout PulseAudioTagWriter) {
        writer.writeU32(index)
        writer.writeString(endpoint.profileName)
        writer.writeString(endpoint.device.name)
        writer.writeSampleSpec(.defaultOutput)
        writer.writeChannelMap(.defaultMap(channels: 2))
        writer.writeU32(Self.invalidIndex) // owner_module
        writer.writeCVolume(.normal(channels: 2))
        writer.writeBool(false) // mute
        writer.writeU32(Self.invalidIndex) // monitor_of_sink
        writer.writeUsec(0) // latency
        writer.writeString("module-macha-coreaudio.c")
        writer.writeU32(0x02) // PA_SOURCE_LATENCY
        if protocolVersion >= 13 {
            writer.writeProplist([:])
            writer.writeUsec(20_000)
        }
        if protocolVersion >= 15 {
            writer.writeVolume(PulseAudioCVolume.norm)
            writer.writeU32(1) // PA_SOURCE_IDLE
            writer.writeU32(65537) // n_volume_steps
            writer.writeU32(Self.invalidIndex) // card
        }
        if protocolVersion >= 16 {
            writer.writeU32(0) // n_ports
            writer.writeString(nil) // active_port
        }
        if protocolVersion >= 21 {
            writer.writeU8(1) // n_formats
            writer.writeFormatInfo(.pcm)
        }
    }

    // MARK: - Outbound Frames

    private func replyWriter(tag: UInt32) -> PulseAudioTagWriter {
        var writer = PulseAudioTagWriter()
        writer.writeU32(PulseAudioCommand.reply.rawValue)
        writer.writeU32(tag)
        return writer
    }

    private func sendEmptyReply(tag: UInt32) {
        sendCommand(replyWriter(tag: tag).data)
    }

    private func sendError(tag: UInt32, code: PulseAudioErrorCode) {
        var writer = PulseAudioTagWriter()
        writer.writeU32(PulseAudioCommand.error.rawValue)
        writer.writeU32(tag)
        writer.writeU32(code.rawValue)
        sendCommand(writer.data)
    }

    private func sendRequest(channel: UInt32, length: UInt32) {
        var writer = PulseAudioTagWriter()
        writer.writeU32(PulseAudioCommand.request.rawValue)
        writer.writeU32(Self.invalidIndex)
        writer.writeU32(channel)
        writer.writeU32(length)
        sendCommand(writer.data)
    }

    private func sendStarted(channel: UInt32) {
        var writer = PulseAudioTagWriter()
        writer.writeU32(PulseAudioCommand.started.rawValue)
        writer.writeU32(Self.invalidIndex)
        writer.writeU32(channel)
        sendCommand(writer.data)
    }

    private func sendCommand(_ payload: Data) {
        let frame = PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: payload)
        writeAll(frame.encode())
    }

    private func writeAll(_ data: Data) {
        guard !closed, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let result = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if result > 0 {
                    written += result
                } else if result < 0 && errno == EINTR {
                    continue
                } else if result < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&pfd, 1, 500)
                    if ready <= 0 {
                        close()
                        return
                    }
                } else {
                    close()
                    return
                }
            }
        }
    }

    private func alignToFrame(_ value: UInt32, frameSize: UInt32) -> UInt32 {
        guard frameSize > 1 else { return value }
        return max(frameSize, (value / frameSize) * frameSize)
    }
}
