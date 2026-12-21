import Darwin
import Foundation
import os

final class PulseAudioClientSession: @unchecked Sendable {
    private static let maxProtocolVersion: UInt32 = 32
    static let invalidIndex: UInt32 = 0xFFFF_FFFF
    private static let maxReadBufferBytes = PulseAudioFrame.descriptorLength + Int(PulseAudioFrame.maxPayloadLength)

    final class PlaybackStreamState: @unchecked Sendable {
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

    final class RecordStreamState: @unchecked Sendable {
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
    let queue: DispatchQueue
    private let defaultSinkProfile: String?
    private let defaultSourceProfile: String?
    let enumerateAudio: @Sendable () -> HostAudioDeviceSnapshot
    let outputBackend: any AudioOutputBackend
    let inputBackend: any AudioInputBackend
    private let onClose: @Sendable (UInt32) -> Void

    private var readSource: DispatchSourceRead?
    private var readBuffer = Data()
    private var writeLock = OSAllocatedUnfairLock(initialState: false)  // closed flag
    var protocolVersion: UInt32 = 32
    var nextChannel: UInt32 = 0
    var nextSinkInputIndex: UInt32 = 1
    var nextSourceOutputIndex: UInt32 = 1
    var playbackStreams: [UInt32: PlaybackStreamState] = [:]
    var recordStreams: [UInt32: RecordStreamState] = [:]
    var closed = false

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
            let tag = try? reader.readU32()
        else {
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
                writer.writeU32(0)  // memblock count
                writer.writeU32(0)  // memblock size
                writer.writeU32(0)  // total memblock count
                writer.writeU32(0)  // total memblock size
                writer.writeU32(0)  // scache size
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
        _ = try reader.readArbitrary()  // cookie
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

    private func resolveDefaultSink(in snapshot: HostAudioDeviceSnapshot) -> HostAudioDeviceSnapshot.Endpoint? {
        resolveDefaultSinkWithIndex(in: snapshot)?.1
    }

    func resolveDefaultSinkWithIndex(in snapshot: HostAudioDeviceSnapshot) -> (
        UInt32, HostAudioDeviceSnapshot.Endpoint
    )? {
        if let profile = defaultSinkProfile,
            let idx = snapshot.outputEndpoints.firstIndex(where: { $0.profileName == profile })
        {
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

    func resolveDefaultSource(in snapshot: HostAudioDeviceSnapshot) -> HostAudioDeviceSnapshot.Endpoint? {
        if let profile = defaultSourceProfile,
            let match = snapshot.inputEndpoints.first(where: { $0.profileName == profile })
        {
            return match
        }
        return snapshot.inputEndpoints.first(where: { $0.device.isDefaultInput }) ?? snapshot.inputEndpoints.first
    }

    func findSink(index: UInt32, name: String?, in snapshot: HostAudioDeviceSnapshot) -> (
        UInt32, HostAudioDeviceSnapshot.Endpoint
    )? {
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

    func findSource(index: UInt32, name: String?, in snapshot: HostAudioDeviceSnapshot) -> (
        UInt32, HostAudioDeviceSnapshot.Endpoint
    )? {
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
            let i = snapshot.inputEndpoints.firstIndex(where: { $0.profileName == match.profileName })
        {
            return (UInt32(i), match)
        }
        return nil
    }

    private func writeSinkInfo(
        index: UInt32, endpoint: HostAudioDeviceSnapshot.Endpoint, into writer: inout PulseAudioTagWriter
    ) {
        writer.writeU32(index)
        writer.writeString(endpoint.profileName)
        writer.writeString(endpoint.device.name)
        writer.writeSampleSpec(.defaultOutput)
        writer.writeChannelMap(.defaultMap(channels: 2))
        writer.writeU32(Self.invalidIndex)  // owner_module
        writer.writeCVolume(.normal(channels: 2))
        writer.writeBool(false)  // mute
        writer.writeU32(Self.invalidIndex)  // monitor_source
        writer.writeString(nil)  // monitor_source_name
        writer.writeUsec(0)  // latency
        writer.writeString("module-macha-coreaudio.c")
        writer.writeU32(0x02)  // PA_SINK_LATENCY
        if protocolVersion >= 13 {
            writer.writeProplist([:])
            writer.writeUsec(20_000)
        }
        if protocolVersion >= 15 {
            writer.writeVolume(PulseAudioCVolume.norm)
            writer.writeU32(0)  // PA_SINK_RUNNING
            writer.writeU32(65537)  // n_volume_steps
            writer.writeU32(Self.invalidIndex)  // card
        }
        if protocolVersion >= 16 {
            writer.writeU32(0)  // n_ports
            writer.writeString(nil)  // active_port
        }
        if protocolVersion >= 21 {
            writer.writeU8(1)  // n_formats
            writer.writeFormatInfo(.pcm)
        }
    }

    private func writeSourceInfo(
        index: UInt32, endpoint: HostAudioDeviceSnapshot.Endpoint, into writer: inout PulseAudioTagWriter
    ) {
        writer.writeU32(index)
        writer.writeString(endpoint.profileName)
        writer.writeString(endpoint.device.name)
        writer.writeSampleSpec(.defaultOutput)
        writer.writeChannelMap(.defaultMap(channels: 2))
        writer.writeU32(Self.invalidIndex)  // owner_module
        writer.writeCVolume(.normal(channels: 2))
        writer.writeBool(false)  // mute
        writer.writeU32(Self.invalidIndex)  // monitor_of_sink
        writer.writeUsec(0)  // latency
        writer.writeString("module-macha-coreaudio.c")
        writer.writeU32(0x02)  // PA_SOURCE_LATENCY
        if protocolVersion >= 13 {
            writer.writeProplist([:])
            writer.writeUsec(20_000)
        }
        if protocolVersion >= 15 {
            writer.writeVolume(PulseAudioCVolume.norm)
            writer.writeU32(1)  // PA_SOURCE_IDLE
            writer.writeU32(65537)  // n_volume_steps
            writer.writeU32(Self.invalidIndex)  // card
        }
        if protocolVersion >= 16 {
            writer.writeU32(0)  // n_ports
            writer.writeString(nil)  // active_port
        }
        if protocolVersion >= 21 {
            writer.writeU8(1)  // n_formats
            writer.writeFormatInfo(.pcm)
        }
    }

    // MARK: - Outbound Frames

    func replyWriter(tag: UInt32) -> PulseAudioTagWriter {
        var writer = PulseAudioTagWriter()
        writer.writeU32(PulseAudioCommand.reply.rawValue)
        writer.writeU32(tag)
        return writer
    }

    func sendEmptyReply(tag: UInt32) {
        sendCommand(replyWriter(tag: tag).data)
    }

    func sendError(tag: UInt32, code: PulseAudioErrorCode) {
        var writer = PulseAudioTagWriter()
        writer.writeU32(PulseAudioCommand.error.rawValue)
        writer.writeU32(tag)
        writer.writeU32(code.rawValue)
        sendCommand(writer.data)
    }

    func sendRequest(channel: UInt32, length: UInt32) {
        var writer = PulseAudioTagWriter()
        writer.writeU32(PulseAudioCommand.request.rawValue)
        writer.writeU32(Self.invalidIndex)
        writer.writeU32(channel)
        writer.writeU32(length)
        sendCommand(writer.data)
    }

    func sendStarted(channel: UInt32) {
        var writer = PulseAudioTagWriter()
        writer.writeU32(PulseAudioCommand.started.rawValue)
        writer.writeU32(Self.invalidIndex)
        writer.writeU32(channel)
        sendCommand(writer.data)
    }

    func sendCommand(_ payload: Data) {
        let frame = PulseAudioFrame(channel: PulseAudioFrame.commandChannel, payload: payload)
        writeAll(frame.encode())
    }

    func writeAll(_ data: Data) {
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

    func alignToFrame(_ value: UInt32, frameSize: UInt32) -> UInt32 {
        guard frameSize > 1 else { return value }
        return max(frameSize, (value / frameSize) * frameSize)
    }
}
