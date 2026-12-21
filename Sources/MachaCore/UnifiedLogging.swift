import Darwin
import Foundation
import os

public enum UnifiedLogging {
    public static let supervisor = Logger(subsystem: "app.macha.supervisor", category: "supervisor")
    private static let output = Logger(subsystem: "app.macha.supervisor", category: "core-output")
    private static let homeAssistant = Logger(subsystem: "app.macha.supervisor", category: "home-assistant")

    static func writeOutput(_ message: String) {
        output.notice("\(message, privacy: .public)")
    }

    static func writeHomeAssistant(_ message: String) {
        homeAssistant.notice("\(message, privacy: .public)")
    }

    static func reportFileError(_ error: Error) {
        homeAssistant.error("Unable to follow Home Assistant log: \(error.localizedDescription, privacy: .public)")
    }
}

final class LogLineBuffer {
    private static let limit = 768
    private var bytes: [UInt8] = []
    private let emit: (String) -> Void

    init(emit: @escaping (String) -> Void) {
        self.emit = emit
    }

    func append(_ data: Data) {
        for byte in data {
            if byte == 10 {
                if bytes.last == 13 { bytes.removeLast() }
                emit(String(decoding: bytes, as: UTF8.self))
                bytes.removeAll(keepingCapacity: true)
            } else {
                bytes.append(byte)
                if bytes.count > Self.limit {
                    var end = Self.limit
                    while end > 0 && bytes[end] & 0xC0 == 0x80 { end -= 1 }
                    if end == 0 { end = Self.limit }
                    emit(String(decoding: bytes.prefix(end), as: UTF8.self))
                    bytes.removeFirst(end)
                }
            }
        }
    }

    func flush() {
        guard !bytes.isEmpty else { return }
        emit(String(decoding: bytes, as: UTF8.self))
        bytes.removeAll(keepingCapacity: true)
    }
}

final class FileLogFollower: @unchecked Sendable {
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private let url: @Sendable () -> URL
    private let lines: LogLineBuffer
    private let reportError: @Sendable (Error) -> Void
    private var handle: FileHandle?
    private var identity: Identity?
    private var offset: UInt64 = 0
    private var boundary = Data()
    private var initialized = false
    private var timer: DispatchSourceTimer?
    private var lastError: String?

    init(
        url: URL, emit: @escaping @Sendable (String) -> Void,
        reportError: @escaping @Sendable (Error) -> Void
    ) {
        self.url = { url }
        self.lines = LogLineBuffer(emit: emit)
        self.reportError = reportError
    }

    init(
        url: @escaping @Sendable () -> URL, emit: @escaping @Sendable (String) -> Void,
        reportError: @escaping @Sendable (Error) -> Void
    ) {
        self.url = url
        self.lines = LogLineBuffer(emit: emit)
        self.reportError = reportError
    }

    deinit {
        timer?.cancel()
        pollReportingErrors()
        lines.flush()
    }

    func start() {
        pollReportingErrors()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "app.macha.supervisor.file-log"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.pollReportingErrors() }
        self.timer = timer
        timer.resume()
    }

    private func pollReportingErrors() {
        do {
            try poll()
            lastError = nil
        } catch {
            let description = error.localizedDescription
            if description != lastError {
                reportError(error)
                lastError = description
            }
        }
    }

    func poll() throws {
        let fd = open(url().path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            initialized = true
            if let handle { _ = try drain(handle) }
            return
        }
        let candidate = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        let candidateIdentity = Identity(device: metadata.st_dev, inode: metadata.st_ino)

        if !initialized {
            initialized = true
            identity = candidateIdentity
            handle = candidate
            offset = UInt64(metadata.st_size)
            try candidate.seek(toOffset: offset)
            boundary = try readBoundary(candidate)
            return
        }

        if identity != candidateIdentity {
            if let handle, try !drain(handle) { return }
            lines.flush()
            handle = candidate
            identity = candidateIdentity
            offset = 0
            boundary = Data()
        }
        guard let handle else { return }
        var current = stat()
        guard fstat(handle.fileDescriptor, &current) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var reset = UInt64(current.st_size) < offset
        if !reset && offset > 0 { reset = try readBoundary(handle) != boundary }
        if reset {
            lines.flush()
            offset = 0
            boundary = Data()
            try handle.seek(toOffset: 0)
        }
        _ = try drain(handle)
    }

    private func drain(_ handle: FileHandle) throws -> Bool {
        for _ in 0..<16 {
            guard let data = try handle.read(upToCount: 64 * 1024), !data.isEmpty else {
                boundary = try readBoundary(handle)
                return true
            }
            offset += UInt64(data.count)
            lines.append(data)
        }
        boundary = try readBoundary(handle)
        return false
    }

    private func readBoundary(_ handle: FileHandle) throws -> Data {
        let count = Int(min(offset, 64))
        guard count > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        let length = pread(handle.fileDescriptor, &bytes, count, off_t(offset - UInt64(count)))
        guard length >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return Data(bytes.prefix(length))
    }
}
