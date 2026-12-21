import AVFoundation
import AudioToolbox
import Foundation
import os

protocol AudioInputStream: AnyObject, Sendable {
    func setCorked(_ corked: Bool)
    func flush()
    func close()
}

protocol AudioInputBackend: Sendable {
    func openInputStream(
        deviceUID: String?,
        sampleSpec: PulseAudioSampleSpec,
        corked: Bool,
        onData: @escaping @Sendable (Data) -> Void
    ) throws -> any AudioInputStream
}

enum HostAudioCaptureError: LocalizedError, Equatable, Sendable {
    case permissionDenied
    case unsupportedSampleSpec
    case queueCreationFailed(OSStatus)
    case deviceSelectionFailed(String, OSStatus)
    case queueStartFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "macOS microphone permission is required for audio input."
        case .unsupportedSampleSpec:
            "Unsupported audio input sample specification."
        case .queueCreationFailed(let status):
            "Failed to create macOS audio input queue (OSStatus \(status))."
        case .deviceSelectionFailed(let uid, let status):
            "Failed to select macOS audio input device '\(uid)' (OSStatus \(status))."
        case .queueStartFailed(let status):
            "Failed to start macOS audio input queue (OSStatus \(status))."
        }
    }
}

struct CoreAudioInputBackend: AudioInputBackend {
    func openInputStream(
        deviceUID: String?,
        sampleSpec: PulseAudioSampleSpec,
        corked: Bool,
        onData: @escaping @Sendable (Data) -> Void
    ) throws -> any AudioInputStream {
        try ensureMicrophoneAccess()
        return try CoreAudioQueueInputStream(
            deviceUID: deviceUID,
            sampleSpec: sampleSpec,
            corked: corked,
            onData: onData
        )
    }

    private func ensureMicrophoneAccess() throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .denied, .restricted:
            throw HostAudioCaptureError.permissionDenied
        case .notDetermined:
            let semaphore = DispatchSemaphore(value: 0)
            let granted = OSAllocatedUnfairLock(initialState: false)
            AVCaptureDevice.requestAccess(for: .audio) { allowed in
                granted.withLock { $0 = allowed }
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + .seconds(30))
            guard granted.withLock({ $0 }) else {
                throw HostAudioCaptureError.permissionDenied
            }
        @unknown default:
            throw HostAudioCaptureError.permissionDenied
        }
    }
}

private final class CoreAudioQueueInputStream: AudioInputStream, @unchecked Sendable {
    private static let bufferCount = 4
    private static let bufferDurationMs = 20

    private struct State {
        var corked: Bool
        var closed = false
    }

    private let sampleSpec: PulseAudioSampleSpec
    private let onData: @Sendable (Data) -> Void
    private let state: OSAllocatedUnfairLock<State>
    private let queueLock = NSLock()
    private let bufferByteSize: UInt32
    private var queue: AudioQueueRef?
    private var buffers: [AudioQueueBufferRef] = []

    init(
        deviceUID: String?,
        sampleSpec: PulseAudioSampleSpec,
        corked: Bool,
        onData: @escaping @Sendable (Data) -> Void
    ) throws {
        guard sampleSpec.isValid,
            sampleSpec.format != .alaw,
            sampleSpec.format != .ulaw
        else {
            throw HostAudioCaptureError.unsupportedSampleSpec
        }
        self.sampleSpec = sampleSpec
        self.onData = onData
        self.state = OSAllocatedUnfairLock(initialState: State(corked: corked))

        let channels = UInt32(sampleSpec.channels)
        let bytesPerFrame = channels * UInt32(MemoryLayout<Float>.size)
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
        let createStatus = AudioQueueNewInput(
            &asbd,
            { userData, queue, buffer, _, _, _ in
                guard let userData else { return }
                let stream = Unmanaged<CoreAudioQueueInputStream>.fromOpaque(userData).takeUnretainedValue()
                stream.handleCapturedBuffer(buffer, on: queue)
            },
            Unmanaged.passUnretained(self).toOpaque(),
            nil,
            nil,
            0,
            &createdQueue
        )
        guard createStatus == noErr, let createdQueue else {
            throw HostAudioCaptureError.queueCreationFailed(createStatus)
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
                throw HostAudioCaptureError.deviceSelectionFailed(deviceUID, selectStatus)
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
                throw HostAudioCaptureError.queueCreationFailed(allocStatus)
            }
            AudioQueueEnqueueBuffer(createdQueue, buffer, 0, nil)
            allocated.append(buffer)
        }
        self.buffers = allocated

        if !corked {
            let startStatus = AudioQueueStart(createdQueue, nil)
            if startStatus != noErr {
                self.queue = nil
                AudioQueueDispose(createdQueue, true)
                throw HostAudioCaptureError.queueStartFailed(startStatus)
            }
        }
    }

    deinit {
        close()
    }

    func setCorked(_ corked: Bool) {
        queueLock.lock()
        defer { queueLock.unlock() }
        guard let queue else { return }
        let shouldUpdate = state.withLock { s -> Bool in
            guard !s.closed, s.corked != corked else { return false }
            s.corked = corked
            return true
        }
        guard shouldUpdate else { return }
        if corked {
            AudioQueuePause(queue)
        } else {
            AudioQueueStart(queue, nil)
        }
    }

    func flush() {
        queueLock.lock()
        defer { queueLock.unlock() }
        guard let queue else { return }
        let isClosed = state.withLock { $0.closed }
        guard !isClosed else { return }
        AudioQueueFlush(queue)
    }

    func close() {
        queueLock.lock()
        let queueToDispose = queue
        queue = nil
        let alreadyClosed = state.withLock { s -> Bool in
            if s.closed { return true }
            s.closed = true
            return false
        }
        if let queueToDispose {
            AudioQueueStop(queueToDispose, true)
            AudioQueueDispose(queueToDispose, true)
        }
        queueLock.unlock()
        _ = alreadyClosed
    }

    private func handleCapturedBuffer(_ buffer: AudioQueueBufferRef, on queue: AudioQueueRef) {
        let (closed, corked) = state.withLock { ($0.closed, $0.corked) }
        guard !closed else { return }

        let byteCount = Int(buffer.pointee.mAudioDataByteSize)
        if !corked && byteCount > 0 {
            let floatData = Data(bytes: buffer.pointee.mAudioData, count: byteCount)
            let converted = PulseAudioPCMConverter.fromFloat32(floatData, format: sampleSpec.format)
            if !converted.isEmpty {
                onData(converted)
            }
        }

        AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
    }
}
