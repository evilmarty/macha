import AudioToolbox
import Foundation
import os

protocol AudioOutputStream: AnyObject, Sendable {
    func enqueue(_ data: Data)
    func setCorked(_ corked: Bool)
    func setVolume(_ gain: Float, muted: Bool)
    func flush()
    func drain(completion: @escaping @Sendable () -> Void)
    func bufferedBytes() -> Int
    func close()
}

protocol AudioOutputBackend: Sendable {
    func openOutputStream(
        deviceUID: String?,
        sampleSpec: PulseAudioSampleSpec,
        corked: Bool,
        onConsumed: @escaping @Sendable (Int) -> Void
    ) throws -> any AudioOutputStream
}

enum HostAudioPlaybackError: LocalizedError, Sendable {
    case unsupportedSampleSpec
    case queueCreationFailed(OSStatus)
    case deviceSelectionFailed(String, OSStatus)
    case queueStartFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unsupportedSampleSpec:
            "Unsupported audio sample specification."
        case .queueCreationFailed(let status):
            "Failed to create macOS audio output queue (OSStatus \(status))."
        case .deviceSelectionFailed(let uid, let status):
            "Failed to select macOS audio output device '\(uid)' (OSStatus \(status))."
        case .queueStartFailed(let status):
            "Failed to start macOS audio output queue (OSStatus \(status))."
        }
    }
}

struct CoreAudioOutputBackend: AudioOutputBackend {
    func openOutputStream(
        deviceUID: String?,
        sampleSpec: PulseAudioSampleSpec,
        corked: Bool,
        onConsumed: @escaping @Sendable (Int) -> Void
    ) throws -> any AudioOutputStream {
        try CoreAudioQueueOutputStream(
            deviceUID: deviceUID,
            sampleSpec: sampleSpec,
            corked: corked,
            onConsumed: onConsumed
        )
    }
}

private final class CoreAudioQueueOutputStream: AudioOutputStream, @unchecked Sendable {
    private static let bufferCount = 4
    private static let bufferDurationMs = 20

    private struct State {
        var pending = Data()
        var corked: Bool
        var closed = false
        var gain: Float = 1.0
        var muted = false
        var drainWaiters: [@Sendable () -> Void] = []
    }

    private let sampleSpec: PulseAudioSampleSpec
    private let floatFrameBytes: Int
    private let sourceBytesPerFloatByteRatio: Double
    private let onConsumed: @Sendable (Int) -> Void
    private let state: OSAllocatedUnfairLock<State>
    private let bufferByteSize: UInt32
    private var queue: AudioQueueRef!
    private var buffers: [AudioQueueBufferRef] = []
    private var retainedSelf: Unmanaged<CoreAudioQueueOutputStream>?

    init(
        deviceUID: String?,
        sampleSpec: PulseAudioSampleSpec,
        corked: Bool,
        onConsumed: @escaping @Sendable (Int) -> Void
    ) throws {
        guard sampleSpec.isValid,
              sampleSpec.format != .alaw,
              sampleSpec.format != .ulaw else {
            throw HostAudioPlaybackError.unsupportedSampleSpec
        }
        self.sampleSpec = sampleSpec
        self.onConsumed = onConsumed
        self.state = OSAllocatedUnfairLock(initialState: State(corked: corked))
        let channels = UInt32(sampleSpec.channels)
        let bytesPerFrame = channels * UInt32(MemoryLayout<Float>.size)
        self.floatFrameBytes = Int(bytesPerFrame)
        self.sourceBytesPerFloatByteRatio = Double(sampleSpec.frameSize) / Double(bytesPerFrame)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleSpec.rate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        let framesPerBuffer = max(256, (Int(sampleSpec.rate) * Self.bufferDurationMs) / 1000)
        self.bufferByteSize = UInt32(framesPerBuffer) * bytesPerFrame

        var createdQueue: AudioQueueRef?
        let unmanaged = Unmanaged.passRetained(self)
        self.retainedSelf = unmanaged

        let createStatus = AudioQueueNewOutput(
            &asbd,
            { userData, queue, buffer in
                guard let userData else { return }
                let stream = Unmanaged<CoreAudioQueueOutputStream>.fromOpaque(userData).takeUnretainedValue()
                stream.fillAndEnqueue(buffer: buffer, on: queue)
            },
            unmanaged.toOpaque(),
            nil,
            nil,
            0,
            &createdQueue
        )
        guard createStatus == noErr, let createdQueue else {
            self.retainedSelf = nil
            unmanaged.release()
            throw HostAudioPlaybackError.queueCreationFailed(createStatus)
        }
        self.queue = createdQueue

        if let deviceUID, !deviceUID.isEmpty {
            var cfUID: CFString = deviceUID as CFString
            let selectStatus = AudioQueueSetProperty(
                createdQueue,
                kAudioQueueProperty_CurrentDevice,
                &cfUID,
                UInt32(MemoryLayout<CFString>.size)
            )
            if selectStatus != noErr {
                AudioQueueDispose(createdQueue, true)
                self.retainedSelf = nil
                unmanaged.release()
                throw HostAudioPlaybackError.deviceSelectionFailed(deviceUID, selectStatus)
            }
        }

        var allocated: [AudioQueueBufferRef] = []
        allocated.reserveCapacity(Self.bufferCount)
        for _ in 0..<Self.bufferCount {
            var buffer: AudioQueueBufferRef?
            let allocStatus = AudioQueueAllocateBuffer(createdQueue, bufferByteSize, &buffer)
            guard allocStatus == noErr, let buffer else {
                AudioQueueDispose(createdQueue, true)
                self.retainedSelf = nil
                unmanaged.release()
                throw HostAudioPlaybackError.queueCreationFailed(allocStatus)
            }
            allocated.append(buffer)
        }
        self.buffers = allocated

        for buffer in allocated {
            memset(buffer.pointee.mAudioData, 0, Int(bufferByteSize))
            buffer.pointee.mAudioDataByteSize = bufferByteSize
            AudioQueueEnqueueBuffer(createdQueue, buffer, 0, nil)
        }

        if !corked {
            let startStatus = AudioQueueStart(createdQueue, nil)
            if startStatus != noErr {
                AudioQueueDispose(createdQueue, true)
                self.retainedSelf = nil
                unmanaged.release()
                throw HostAudioPlaybackError.queueStartFailed(startStatus)
            }
        }
    }

    func enqueue(_ data: Data) {
        guard !data.isEmpty else { return }
        let (gain, muted, closed) = state.withLock { ($0.gain, $0.muted, $0.closed) }
        guard !closed else { return }
        let floatData = PulseAudioPCMConverter.toFloat32(
            data,
            format: sampleSpec.format,
            gain: muted ? 0.0 : gain
        )
        guard !floatData.isEmpty else { return }
        state.withLock { state in
            guard !state.closed else { return }
            state.pending.append(floatData)
        }
    }

    func setCorked(_ corked: Bool) {
        let shouldUpdate = state.withLock { state -> Bool in
            guard !state.closed, state.corked != corked else { return false }
            state.corked = corked
            return true
        }
        guard shouldUpdate else { return }
        if corked {
            AudioQueuePause(queue)
        } else {
            AudioQueueStart(queue, nil)
        }
    }

    func setVolume(_ gain: Float, muted: Bool) {
        state.withLock { state in
            state.gain = gain
            state.muted = muted
        }
    }

    func flush() {
        let waiters = state.withLock { state -> [@Sendable () -> Void] in
            state.pending.removeAll(keepingCapacity: true)
            let existing = state.drainWaiters
            state.drainWaiters.removeAll()
            return existing
        }
        for waiter in waiters { waiter() }
    }

    func drain(completion: @escaping @Sendable () -> Void) {
        let immediate = state.withLock { state -> Bool in
            if state.closed || state.pending.isEmpty {
                return true
            }
            state.drainWaiters.append(completion)
            return false
        }
        if immediate {
            completion()
        }
    }

    func bufferedBytes() -> Int {
        let floatBytes = state.withLock { $0.pending.count }
        return Int((Double(floatBytes) * sourceBytesPerFloatByteRatio).rounded())
    }

    func close() {
        let (wasClosed, waiters) = state.withLock { state -> (Bool, [@Sendable () -> Void]) in
            if state.closed { return (true, []) }
            state.closed = true
            state.pending.removeAll()
            let existing = state.drainWaiters
            state.drainWaiters.removeAll()
            return (false, existing)
        }
        guard !wasClosed else { return }
        AudioQueueStop(queue, true)
        AudioQueueDispose(queue, true)
        for waiter in waiters { waiter() }
        if let retained = retainedSelf {
            retainedSelf = nil
            retained.release()
        }
    }

    private func fillAndEnqueue(buffer: AudioQueueBufferRef, on queue: AudioQueueRef) {
        let capacity = Int(bufferByteSize)
        let (chunk, closed, waiters): (Data, Bool, [@Sendable () -> Void]) = state.withLock { state in
            if state.closed {
                return (Data(), true, [])
            }
            let take = min(capacity, state.pending.count)
            let bytes: Data
            if take > 0 {
                bytes = Data(state.pending.prefix(take))
                state.pending.removeFirst(take)
            } else {
                bytes = Data()
            }
            let readyWaiters: [@Sendable () -> Void]
            if state.pending.isEmpty && !state.drainWaiters.isEmpty {
                readyWaiters = state.drainWaiters
                state.drainWaiters.removeAll()
            } else {
                readyWaiters = []
            }
            return (bytes, false, readyWaiters)
        }

        guard !closed else { return }

        if !chunk.isEmpty {
            chunk.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    memcpy(buffer.pointee.mAudioData, base, chunk.count)
                }
            }
        }
        if chunk.count < capacity {
            memset(buffer.pointee.mAudioData.advanced(by: chunk.count), 0, capacity - chunk.count)
        }
        buffer.pointee.mAudioDataByteSize = bufferByteSize
        AudioQueueEnqueueBuffer(queue, buffer, 0, nil)

        if !chunk.isEmpty {
            let consumedSourceBytes = Int((Double(chunk.count) * sourceBytesPerFloatByteRatio).rounded())
            if consumedSourceBytes > 0 {
                onConsumed(consumedSourceBytes)
            }
        }
        for waiter in waiters {
            waiter()
        }
    }
}
