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
    private static let maxPendingBytes = 4 * 1024 * 1024
    private static let compactionThreshold = 64 * 1024

    private struct State {
        var pending = Data()
        var pendingOffset = 0
        var corked: Bool
        var closed = false
        var gain: Float = 1.0
        var muted = false
        var drainWaiters: [@Sendable () -> Void] = []

        var pendingCount: Int { pending.count - pendingOffset }
    }

    private let sampleSpec: PulseAudioSampleSpec
    private let floatFrameBytes: Int
    private let sourceBytesPerFloatByteRatio: Double
    private let onConsumed: @Sendable (Int) -> Void
    private let state: OSAllocatedUnfairLock<State>
    private let queueLock = NSLock()
    private let bufferByteSize: UInt32
    private var queue: AudioQueueRef?
    private var buffers: [AudioQueueBufferRef] = []

    init(
        deviceUID: String?,
        sampleSpec: PulseAudioSampleSpec,
        corked: Bool,
        onConsumed: @escaping @Sendable (Int) -> Void
    ) throws {
        guard sampleSpec.isValid,
            sampleSpec.format != .alaw,
            sampleSpec.format != .ulaw
        else {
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
        let createStatus = AudioQueueNewOutput(
            &asbd,
            { userData, queue, buffer in
                guard let userData else { return }
                let stream = Unmanaged<CoreAudioQueueOutputStream>.fromOpaque(userData).takeUnretainedValue()
                stream.fillAndEnqueue(buffer: buffer, on: queue)
            },
            Unmanaged.passUnretained(self).toOpaque(),
            nil,
            nil,
            0,
            &createdQueue
        )
        guard createStatus == noErr, let createdQueue else {
            throw HostAudioPlaybackError.queueCreationFailed(createStatus)
        }
        self.queue = createdQueue

        if let deviceUID, !deviceUID.isEmpty {
            let cfUID = deviceUID as CFString
            var cfUIDPointer = Unmanaged.passUnretained(cfUID).toOpaque()
            let selectStatus = AudioQueueSetProperty(
                createdQueue,
                kAudioQueueProperty_CurrentDevice,
                &cfUIDPointer,
                UInt32(MemoryLayout<UnsafeMutableRawPointer>.size)
            )
            if selectStatus != noErr {
                self.queue = nil
                AudioQueueDispose(createdQueue, true)
                throw HostAudioPlaybackError.deviceSelectionFailed(deviceUID, selectStatus)
            }
        }

        var allocated: [AudioQueueBufferRef] = []
        allocated.reserveCapacity(Self.bufferCount)
        for _ in 0..<Self.bufferCount {
            var buffer: AudioQueueBufferRef?
            let allocStatus = AudioQueueAllocateBuffer(createdQueue, bufferByteSize, &buffer)
            guard allocStatus == noErr, let buffer else {
                self.queue = nil
                AudioQueueDispose(createdQueue, true)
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
                self.queue = nil
                AudioQueueDispose(createdQueue, true)
                throw HostAudioPlaybackError.queueStartFailed(startStatus)
            }
        }
    }

    deinit {
        close()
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
            if state.pendingOffset > 0 && state.pendingCount == 0 {
                state.pending.removeAll(keepingCapacity: true)
                state.pendingOffset = 0
            }
            let maxBytes = Self.maxPendingBytes - (Self.maxPendingBytes % max(1, floatFrameBytes))
            if floatData.count >= maxBytes {
                let keep = floatData.suffix(maxBytes)
                state.pending = Data(keep)
                state.pendingOffset = 0
                return
            }
            state.pending.append(floatData)
            let excess = state.pendingCount - maxBytes
            if excess > 0 {
                let alignedExcess = ((excess + floatFrameBytes - 1) / max(1, floatFrameBytes)) * max(1, floatFrameBytes)
                state.pendingOffset = min(state.pending.count, state.pendingOffset + alignedExcess)
                if state.pendingOffset >= Self.compactionThreshold {
                    state.pending.removeFirst(state.pendingOffset)
                    state.pendingOffset = 0
                }
            }
        }
    }

    func setCorked(_ corked: Bool) {
        queueLock.lock()
        defer { queueLock.unlock() }
        guard let queue else { return }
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
            state.pendingOffset = 0
            let existing = state.drainWaiters
            state.drainWaiters.removeAll()
            return existing
        }
        for waiter in waiters { waiter() }
    }

    func drain(completion: @escaping @Sendable () -> Void) {
        let immediate = state.withLock { state -> Bool in
            if state.closed || state.pendingCount == 0 {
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
        let floatBytes = state.withLock { $0.pendingCount }
        return Int((Double(floatBytes) * sourceBytesPerFloatByteRatio).rounded())
    }

    func close() {
        queueLock.lock()
        let queueToDispose = queue
        queue = nil
        let (wasClosed, waiters) = state.withLock { state -> (Bool, [@Sendable () -> Void]) in
            if state.closed { return (true, []) }
            state.closed = true
            state.pending.removeAll()
            state.pendingOffset = 0
            let existing = state.drainWaiters
            state.drainWaiters.removeAll()
            return (false, existing)
        }
        if let queueToDispose {
            AudioQueueStop(queueToDispose, true)
            AudioQueueDispose(queueToDispose, true)
        }
        queueLock.unlock()
        guard !wasClosed else { return }
        for waiter in waiters { waiter() }
    }

    private func fillAndEnqueue(buffer: AudioQueueBufferRef, on queue: AudioQueueRef) {
        let capacity = Int(bufferByteSize)
        nonisolated(unsafe) let destination = buffer.pointee.mAudioData
        let (copied, closed, waiters): (Int, Bool, [@Sendable () -> Void]) = state.withLock { state in
            if state.closed {
                return (0, true, [])
            }
            let available = state.pendingCount
            let take = min(capacity, available)
            if take > 0 {
                let offset = state.pendingOffset
                state.pending.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        memcpy(destination, base.advanced(by: offset), take)
                    }
                }
                state.pendingOffset += take
                if state.pendingOffset == state.pending.count {
                    state.pending.removeAll(keepingCapacity: true)
                    state.pendingOffset = 0
                } else if state.pendingOffset >= Self.compactionThreshold {
                    state.pending.removeFirst(state.pendingOffset)
                    state.pendingOffset = 0
                }
            }
            let readyWaiters: [@Sendable () -> Void]
            if state.pendingCount == 0 && !state.drainWaiters.isEmpty {
                readyWaiters = state.drainWaiters
                state.drainWaiters.removeAll()
            } else {
                readyWaiters = []
            }
            return (take, false, readyWaiters)
        }

        guard !closed else { return }

        if copied < capacity {
            memset(buffer.pointee.mAudioData.advanced(by: copied), 0, capacity - copied)
        }
        buffer.pointee.mAudioDataByteSize = bufferByteSize
        AudioQueueEnqueueBuffer(queue, buffer, 0, nil)

        if copied > 0 {
            let consumedSourceBytes = Int((Double(copied) * sourceBytesPerFloatByteRatio).rounded())
            if consumedSourceBytes > 0 {
                onConsumed(consumedSourceBytes)
            }
        }
        for waiter in waiters {
            waiter()
        }
    }
}
