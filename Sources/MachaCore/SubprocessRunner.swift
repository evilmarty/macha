import Darwin
import Foundation
import os

enum SubprocessError: LocalizedError, Equatable {
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .timedOut(let executable):
            "\(executable) timed out."
        }
    }
}

struct SubprocessResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data

    var stdoutString: String {
        String(decoding: stdout, as: UTF8.self)
    }

    var stderrString: String {
        String(decoding: stderr, as: UTF8.self)
    }
}

enum SubprocessOutput: @unchecked Sendable {
    case discard
    case capture(maxBytes: Int = 1_048_576)
    case fileHandle(FileHandle)
}

enum SubprocessRunner {
    static func run(
        executable: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil,
        standardOutput: SubprocessOutput = .discard,
        standardError: SubprocessOutput = .discard,
        timeout: Duration? = nil
    ) async throws -> SubprocessResult {
        try Task.checkCancellation()

        let controller = RunController(
            executable: executable,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: environment,
            standardOutput: standardOutput,
            standardError: standardError,
            timeout: timeout
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                controller.start(continuation: continuation)
            }
        } onCancel: {
            controller.cancel()
        }
    }
}

private final class PipeDrainer: @unchecked Sendable {
    private let readHandle: FileHandle
    private let maxBytes: Int
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var buffer = Data()
    private var finished = false

    init(readHandle: FileHandle, maxBytes: Int, queue: DispatchQueue) {
        self.readHandle = readHandle
        self.maxBytes = max(0, maxBytes)
        self.queue = queue
    }

    func start() {
        let fd = readHandle.fileDescriptor
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainAvailable()
        }
        let handle = readHandle
        source.setCancelHandler {
            try? handle.close()
        }
        self.source = source
        source.resume()
    }

    func finishAndTakeData() -> Data {
        drainAvailable()
        stopSource()
        return buffer
    }

    func cancel() {
        stopSource()
    }

    private func drainAvailable() {
        guard !finished else { return }
        let fd = readHandle.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                append(chunk[0..<count])
            } else if count == 0 {
                stopSource()
                return
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                stopSource()
                return
            }
        }
    }

    private func append(_ bytes: ArraySlice<UInt8>) {
        guard maxBytes > 0 else { return }
        if bytes.count >= maxBytes {
            buffer = Data(bytes.suffix(maxBytes))
            return
        }
        buffer.append(contentsOf: bytes)
        if buffer.count > maxBytes {
            buffer.removeFirst(buffer.count - maxBytes)
        }
    }

    private func stopSource() {
        guard !finished else { return }
        finished = true
        if let source {
            self.source = nil
            source.cancel()
        } else {
            try? readHandle.close()
        }
    }
}

private final class RunController: @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<SubprocessResult, Error>?
        var process: Process?
        var timer: DispatchSourceTimer?
        var stdoutDrainer: PipeDrainer?
        var stderrDrainer: PipeDrainer?
        var cancelled = false
        var completed = false
    }

    private let executable: String
    private let arguments: [String]
    private let currentDirectory: URL?
    private let environment: [String: String]?
    private let standardOutput: SubprocessOutput
    private let standardError: SubprocessOutput
    private let timeout: Duration?
    private let drainQueue = DispatchQueue(label: "app.macha.subprocess-drain", qos: .utility)
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        executable: String,
        arguments: [String],
        currentDirectory: URL?,
        environment: [String: String]?,
        standardOutput: SubprocessOutput,
        standardError: SubprocessOutput,
        timeout: Duration?
    ) {
        self.executable = executable
        self.arguments = arguments
        self.currentDirectory = currentDirectory
        self.environment = environment
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.timeout = timeout
    }

    func start(continuation: CheckedContinuation<SubprocessResult, Error>) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        if let environment {
            process.environment = environment
        }
        process.standardInput = FileHandle.nullDevice

        var stdoutPipe: (pipe: Pipe, maxBytes: Int)?
        switch standardOutput {
        case .discard:
            process.standardOutput = FileHandle.nullDevice
        case .capture(let maxBytes):
            let pipe = Pipe()
            process.standardOutput = pipe
            stdoutPipe = (pipe, maxBytes)
        case .fileHandle(let handle):
            process.standardOutput = handle
        }

        var stderrPipe: (pipe: Pipe, maxBytes: Int)?
        switch standardError {
        case .discard:
            process.standardError = FileHandle.nullDevice
        case .capture(let maxBytes):
            let pipe = Pipe()
            process.standardError = pipe
            stderrPipe = (pipe, maxBytes)
        case .fileHandle(let handle):
            process.standardError = handle
        }

        let alreadyCancelled = state.withLock { locked -> Bool in
            if locked.cancelled {
                locked.completed = true
                return true
            }
            locked.continuation = continuation
            locked.process = process
            return false
        }
        if alreadyCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }

        process.terminationHandler = { [self] terminated in
            handleTermination(exitCode: terminated.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            let pending = state.withLock { locked -> CheckedContinuation<SubprocessResult, Error>? in
                locked.completed = true
                locked.process = nil
                let cont = locked.continuation
                locked.continuation = nil
                return cont
            }
            pending?.resume(throwing: error)
            return
        }

        try? stdoutPipe?.pipe.fileHandleForWriting.close()
        try? stderrPipe?.pipe.fileHandleForWriting.close()

        let stdoutDrainer = stdoutPipe.map {
            PipeDrainer(readHandle: $0.pipe.fileHandleForReading, maxBytes: $0.maxBytes, queue: drainQueue)
        }
        let stderrDrainer = stderrPipe.map {
            PipeDrainer(readHandle: $0.pipe.fileHandleForReading, maxBytes: $0.maxBytes, queue: drainQueue)
        }

        let cancelledDuringLaunch = state.withLock { locked -> Bool in
            if locked.cancelled || locked.completed {
                return true
            }
            locked.stdoutDrainer = stdoutDrainer
            locked.stderrDrainer = stderrDrainer
            return false
        }

        if cancelledDuringLaunch {
            if process.isRunning {
                process.terminate()
            }
            try? stdoutPipe?.pipe.fileHandleForReading.close()
            try? stderrPipe?.pipe.fileHandleForReading.close()
            return
        }

        stdoutDrainer?.start()
        stderrDrainer?.start()

        if let timeout {
            let timer = DispatchSource.makeTimerSource(queue: drainQueue)
            let nanoseconds =
                timeout.components.seconds * 1_000_000_000
                + timeout.components.attoseconds / 1_000_000_000
            let clamped = max(1, nanoseconds)
            timer.schedule(deadline: .now() + .nanoseconds(Int(min(clamped, Int64(Int.max)))))
            timer.setEventHandler { [self] in
                handleTimeout()
            }
            let shouldResume = state.withLock { locked -> Bool in
                guard !locked.completed, !locked.cancelled else { return false }
                locked.timer = timer
                return true
            }
            timer.resume()
            if !shouldResume {
                timer.cancel()
            }
        }
    }

    func cancel() {
        let (process, timer, continuation, stdoutDrainer, stderrDrainer) = state.withLock {
            locked
                -> (
                    Process?, DispatchSourceTimer?, CheckedContinuation<SubprocessResult, Error>?, PipeDrainer?,
                    PipeDrainer?
                ) in
            locked.cancelled = true
            guard !locked.completed else { return (nil, nil, nil, nil, nil) }
            locked.completed = true
            let result = (locked.process, locked.timer, locked.continuation, locked.stdoutDrainer, locked.stderrDrainer)
            locked.process = nil
            locked.timer = nil
            locked.continuation = nil
            locked.stdoutDrainer = nil
            locked.stderrDrainer = nil
            return result
        }
        timer?.cancel()
        if let process, process.isRunning {
            process.terminate()
        }
        if stdoutDrainer != nil || stderrDrainer != nil {
            drainQueue.async {
                stdoutDrainer?.cancel()
                stderrDrainer?.cancel()
            }
        }
        continuation?.resume(throwing: CancellationError())
    }

    private func handleTimeout() {
        let (process, timer, continuation, stdoutDrainer, stderrDrainer) = state.withLock {
            locked
                -> (
                    Process?, DispatchSourceTimer?, CheckedContinuation<SubprocessResult, Error>?, PipeDrainer?,
                    PipeDrainer?
                ) in
            guard !locked.completed else { return (nil, nil, nil, nil, nil) }
            locked.completed = true
            let result = (locked.process, locked.timer, locked.continuation, locked.stdoutDrainer, locked.stderrDrainer)
            locked.process = nil
            locked.timer = nil
            locked.continuation = nil
            locked.stdoutDrainer = nil
            locked.stderrDrainer = nil
            return result
        }
        timer?.cancel()
        if let process, process.isRunning {
            process.terminate()
        }
        stdoutDrainer?.cancel()
        stderrDrainer?.cancel()
        continuation?.resume(throwing: SubprocessError.timedOut(executable))
    }

    private func handleTermination(exitCode: Int32) {
        drainQueue.async { [self] in
            let (timer, continuation, stdoutDrainer, stderrDrainer) = state.withLock {
                locked
                    -> (DispatchSourceTimer?, CheckedContinuation<SubprocessResult, Error>?, PipeDrainer?, PipeDrainer?)
                in
                guard !locked.completed else { return (nil, nil, nil, nil) }
                locked.completed = true
                let result = (locked.timer, locked.continuation, locked.stdoutDrainer, locked.stderrDrainer)
                locked.process = nil
                locked.timer = nil
                locked.continuation = nil
                locked.stdoutDrainer = nil
                locked.stderrDrainer = nil
                return result
            }
            timer?.cancel()
            let stdout = stdoutDrainer?.finishAndTakeData() ?? Data()
            let stderr = stderrDrainer?.finishAndTakeData() ?? Data()
            continuation?.resume(returning: SubprocessResult(exitCode: exitCode, stdout: stdout, stderr: stderr))
        }
    }
}
