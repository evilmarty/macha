import Foundation

extension PulseAudioClientSession {
    func handleCreatePlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let sampleSpec = try reader.readSampleSpec()
        let channelMap = try reader.readChannelMap()
        let requestedSinkIndex = try reader.readU32()
        let requestedSinkName = try reader.readString()
        let requestedMaxLength = try reader.readU32()
        let corked = try reader.readBool()
        let requestedTLength = try reader.readU32()
        let requestedPrebuf = try reader.readU32()
        let requestedMinreq = try reader.readU32()
        _ = try reader.readU32()  // syncid
        let volume = try reader.readCVolume()

        var muted = false
        if protocolVersion >= 12 {
            _ = try reader.readBool()  // no_remap
            _ = try reader.readBool()  // no_remix
            _ = try reader.readBool()  // fix_format
            _ = try reader.readBool()  // fix_rate
            _ = try reader.readBool()  // fix_channels
            _ = try reader.readBool()  // no_move
            _ = try reader.readBool()  // variable_rate
        }
        if protocolVersion >= 13 {
            muted = try reader.readBool()
            _ = try reader.readBool()  // adjust_latency
            _ = try reader.readProplist()
        }
        if protocolVersion >= 14 {
            _ = try reader.readBool()  // volume_set
            _ = try reader.readBool()  // early_requests
        }
        if protocolVersion >= 15 {
            _ = try reader.readBool()  // muted_set
            _ = try reader.readBool()  // dont_inhibit_auto_suspend
            _ = try reader.readBool()  // fail_on_suspend
        }
        if protocolVersion >= 17 {
            _ = try reader.readBool()  // relative_volume
        }
        if protocolVersion >= 18 {
            _ = try reader.readBool()  // passthrough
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
        let resolvedSink =
            findSink(index: requestedSinkIndex, name: requestedSinkName, in: snapshot)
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
        let tlength =
            requestedTLength == Self.invalidIndex
            ? defaultTLength
            : alignToFrame(max(frameSize * 64, min(requestedTLength, 2 * 1024 * 1024)), frameSize: frameSize)
        let maxlength =
            requestedMaxLength == Self.invalidIndex
            ? max(tlength * 2, 1024 * 1024)
            : max(tlength, min(requestedMaxLength, 4 * 1024 * 1024))
        let minreq =
            requestedMinreq == Self.invalidIndex
            ? alignToFrame(max(frameSize * 32, tlength / 4), frameSize: frameSize)
            : alignToFrame(max(frameSize, min(requestedMinreq, tlength)), frameSize: frameSize)
        let prebuf =
            requestedPrebuf == Self.invalidIndex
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
        writer.writeU32(tlength)  // missing bytes requested immediately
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
            writer.writeBool(false)  // sink_suspended
        }
        if protocolVersion >= 13 {
            writer.writeUsec(20_000)  // configured_sink_latency
        }
        if protocolVersion >= 21 {
            writer.writeFormatInfo(.pcm)
        }
        sendCommand(writer.data)

        if !corked && protocolVersion >= 15 {
            sendStarted(channel: channel)
        }
    }

    func handleDeletePlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        guard let streamState = playbackStreams.removeValue(forKey: channel) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.stream.close()
        sendEmptyReply(tag: tag)
    }

    func handleCorkPlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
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

    func handleFlushPlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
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

    func handleDrainPlaybackStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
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

    func handleGetPlaybackLatency(tag: UInt32, reader: inout PulseAudioTagReader) throws {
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
        writer.writeUsec(0)  // source_usec
        writer.writeBool(!streamState.corked)
        writer.writeTimeval(clientTime)
        writer.writeTimeval(.now())
        writer.writeS64(streamState.writeIndex)
        writer.writeS64(streamState.readIndex)
        if protocolVersion >= 13 {
            writer.writeU64(0)  // underrun_for
            writer.writeU64(streamState.playingFor)
        }
        sendCommand(writer.data)
    }

    func handleSetPlaybackStreamBufferAttr(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        let maxlength = try reader.readU32()
        let tlength = try reader.readU32()
        let prebuf = try reader.readU32()
        let minreq = try reader.readU32()
        if protocolVersion >= 13 && !reader.isAtEnd {
            _ = try reader.readBool()  // adjust_latency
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

    func handleSetSinkInputVolume(tag: UInt32, reader: inout PulseAudioTagReader) throws {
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

    func handleSetSinkInputMute(tag: UInt32, reader: inout PulseAudioTagReader) throws {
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

    func handleBytesConsumed(channel: UInt32, count: Int) {
        guard !closed, let streamState = playbackStreams[channel], count > 0 else { return }
        streamState.readIndex += Int64(count)
        streamState.playingFor += UInt64(count)
        sendRequest(channel: channel, length: UInt32(clamping: count))
    }

    // MARK: - Record Stream Lifecycle

    func handleCreateRecordStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let sampleSpec = try reader.readSampleSpec()
        let channelMap = try reader.readChannelMap()
        let requestedSourceIndex = try reader.readU32()
        let requestedSourceName = try reader.readString()
        let requestedMaxLength = try reader.readU32()
        let corked = try reader.readBool()
        let requestedFragsize = try reader.readU32()

        if protocolVersion >= 12 {
            _ = try reader.readBool()  // no_remap
            _ = try reader.readBool()  // no_remix
            _ = try reader.readBool()  // fix_format
            _ = try reader.readBool()  // fix_rate
            _ = try reader.readBool()  // fix_channels
            _ = try reader.readBool()  // no_move
            _ = try reader.readBool()  // variable_rate
        }
        if protocolVersion >= 13 {
            _ = try reader.readBool()  // peak_detect
            _ = try reader.readBool()  // adjust_latency
            _ = try reader.readProplist()
            _ = try reader.readU32()  // direct_on_input
        }
        if protocolVersion >= 14 {
            _ = try reader.readBool()  // early_requests
        }
        if protocolVersion >= 15 {
            _ = try reader.readBool()  // dont_inhibit_auto_suspend
            _ = try reader.readBool()  // fail_on_suspend
        }
        if protocolVersion >= 22 && !reader.isAtEnd {
            let formatCount = Int(try reader.readU8())
            for _ in 0..<formatCount {
                _ = try reader.readFormatInfo()
            }
            if !reader.isAtEnd {
                _ = try reader.readCVolume()  // volume
                _ = try reader.readBool()  // muted
                _ = try reader.readBool()  // volume_set
                _ = try reader.readBool()  // muted_set
                _ = try reader.readBool()  // relative_volume
                _ = try reader.readBool()  // passthrough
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
        let fragsize =
            requestedFragsize == Self.invalidIndex
            ? defaultFragsize
            : alignToFrame(max(frameSize * 32, min(requestedFragsize, 1024 * 1024)), frameSize: frameSize)
        let maxlength =
            requestedMaxLength == Self.invalidIndex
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
                        writer.writeBool(false)  // source_suspended
                    }
                    if protoVersion >= 13 {
                        writer.writeUsec(20_000)  // configured_source_latency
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

    func handleDeleteRecordStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        guard let streamState = recordStreams.removeValue(forKey: channel) else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.stream.close()
        sendEmptyReply(tag: tag)
    }

    func handleCorkRecordStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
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

    func handleFlushRecordStream(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        guard let streamState = recordStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        streamState.stream.flush()
        streamState.readIndex = streamState.writeIndex
        sendEmptyReply(tag: tag)
    }

    func handleGetRecordLatency(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        let clientTime = try reader.readTimeval()
        guard let streamState = recordStreams[channel] else {
            sendError(tag: tag, code: .noEntity)
            return
        }
        var writer = replyWriter(tag: tag)
        writer.writeUsec(0)  // monitor_usec
        writer.writeUsec(20_000)  // source_usec
        writer.writeBool(!streamState.corked)
        writer.writeTimeval(clientTime)
        writer.writeTimeval(.now())
        writer.writeS64(streamState.writeIndex)
        writer.writeS64(streamState.readIndex)
        sendCommand(writer.data)
    }

    func handleSetRecordStreamBufferAttr(tag: UInt32, reader: inout PulseAudioTagReader) throws {
        let channel = try reader.readU32()
        let maxlength = try reader.readU32()
        let fragsize = try reader.readU32()
        if protocolVersion >= 13 && !reader.isAtEnd {
            _ = try reader.readBool()  // adjust_latency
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

    func handleCapturedPCM(channel: UInt32, data: Data) {
        guard !closed, !data.isEmpty, let streamState = recordStreams[channel], !streamState.corked else {
            return
        }
        streamState.writeIndex += Int64(data.count)
        streamState.readIndex += Int64(data.count)
        let frame = PulseAudioFrame(channel: channel, payload: data)
        writeAll(frame.encode())
    }

    // MARK: - Device Resolution & Serialization

}
