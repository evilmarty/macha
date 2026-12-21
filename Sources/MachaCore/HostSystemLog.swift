import Darwin
import Foundation

final class HostSystemLog: SupervisorLogSource, Sendable {
    static let defaultURL = URL(fileURLWithPath: "/var/log/system.log")
    static let defaultMaxBytes = 1_048_576
    static let defaultPollInterval: Duration = .milliseconds(500)
    private static let readChunkSize = 64 * 1024
    private static let boundarySize = 64
    private static let fingerprintLimit = 64

    private struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    private final class OwnedFD: @unchecked Sendable {
        let fd: Int32

        init(_ fd: Int32) {
            self.fd = fd
        }

        deinit {
            Darwin.close(fd)
        }
    }

    private struct FileSnapshot: Sendable {
        let identity: FileIdentity
        let handle: OwnedFD
        let windowStart: UInt64
        let windowEnd: UInt64
        let data: Data
        let boundary: Data
    }

    let url: URL
    let maxBytes: Int
    let pollInterval: Duration

    init(
        url: URL = HostSystemLog.defaultURL,
        maxBytes: Int = HostSystemLog.defaultMaxBytes,
        pollInterval: Duration = HostSystemLog.defaultPollInterval
    ) {
        precondition(maxBytes > 0)
        self.url = url
        self.maxBytes = maxBytes
        self.pollInterval = pollInterval
    }

    func query(range: String?, lines: Int?, follow: Bool) throws -> SupervisorLog.Selection {
        guard lines == nil || (1...10_000).contains(lines!) else {
            throw SupervisorLogError.invalidRange
        }
        let parsedRange = try range.map(SupervisorLogRange.parse)

        guard let snapshot = try readSnapshot() else {
            if parsedRange?.cursor != nil {
                throw SupervisorLogError.staleCursor
            }
            guard follow else {
                return SupervisorLog.Selection(data: Data(), cursor: nil, stream: nil)
            }
            let stream = makeFollowStream(initialSnapshot: nil, initialOutput: Data())
            return SupervisorLog.Selection(data: Data(), cursor: nil, stream: stream)
        }

        let bytes = [UInt8](snapshot.data)
        var starts: [Int] = bytes.isEmpty ? [] : [0]
        for index in bytes.indices where bytes[index] == 10 && index + 1 < bytes.count {
            starts.append(index + 1)
        }

        var start: Int
        var end: Int
        var priorCursor: String?
        if let parsedRange {
            let anchor: Int
            if let cursor = parsedRange.cursor {
                priorCursor = cursor
                guard let decoded = Self.parseCursor(cursor),
                    decoded.identity == snapshot.identity,
                    decoded.offset >= snapshot.windowStart,
                    decoded.offset < snapshot.windowEnd
                else {
                    throw SupervisorLogError.staleCursor
                }
                let relative = Int(decoded.offset - snapshot.windowStart)
                guard let index = starts.firstIndex(of: relative),
                    Self.lineFingerprint(in: bytes, startingAt: relative) == decoded.fingerprint
                else {
                    throw SupervisorLogError.staleCursor
                }
                anchor = index
            } else {
                anchor = parsedRange.skip < 0 ? starts.count : 0
            }
            start = min(starts.count, max(0, anchor + parsedRange.skip))
            end = min(starts.count, start + (parsedRange.count ?? starts.count))
        } else {
            start = max(0, starts.count - (lines ?? starts.count))
            end = starts.count
        }
        if follow { end = starts.count }

        let lower = start < starts.count ? starts[start] : bytes.count
        let upper = end < starts.count ? starts[end] : bytes.count
        let output = Data(bytes[lower..<upper])
        let cursor: String?
        if start < starts.count {
            let fileOffset = snapshot.windowStart + UInt64(lower)
            let fingerprint = Self.lineFingerprint(in: bytes, startingAt: lower)
            cursor = Self.formatCursor(identity: snapshot.identity, offset: fileOffset, fingerprint: fingerprint)
        } else {
            cursor = priorCursor
        }

        guard follow else {
            return SupervisorLog.Selection(data: output, cursor: cursor, stream: nil)
        }
        let stream = makeFollowStream(initialSnapshot: snapshot, initialOutput: output)
        return SupervisorLog.Selection(data: output, cursor: cursor, stream: stream)
    }

    private func readSnapshot() throws -> FileSnapshot? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = OwnedFD(fd)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else {
            throw POSIXError(.EINVAL)
        }
        let identity = FileIdentity(device: metadata.st_dev, inode: metadata.st_ino)
        let fileSize = UInt64(max(0, metadata.st_size))
        guard fileSize > 0 else {
            return FileSnapshot(
                identity: identity, handle: handle, windowStart: 0, windowEnd: 0,
                data: Data(), boundary: Data())
        }

        let rawStart: UInt64 = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        var data = try Self.preadAll(fd: fd, offset: rawStart, count: Int(fileSize - rawStart))
        var windowStart = rawStart
        let windowEnd = rawStart + UInt64(data.count)

        if rawStart > 0 && !data.isEmpty {
            let prevByte = try Self.preadAll(fd: fd, offset: rawStart - 1, count: 1)
            if prevByte.first != 0x0A,
                let newlineIndex = data.firstIndex(of: 0x0A),
                newlineIndex + 1 < data.count
            {
                let dropCount = newlineIndex + 1
                data = Data(data.dropFirst(dropCount))
                windowStart += UInt64(dropCount)
            }
        }

        let boundary = try Self.readBoundary(fd: fd, offset: windowEnd)
        return FileSnapshot(
            identity: identity, handle: handle, windowStart: windowStart,
            windowEnd: windowEnd, data: data, boundary: boundary)
    }

    private func makeFollowStream(
        initialSnapshot: FileSnapshot?,
        initialOutput: Data
    ) -> AsyncThrowingStream<Data, Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(128)
        )
        if !initialOutput.isEmpty {
            continuation.yield(initialOutput)
        }
        let url = self.url
        let maxBytes = self.maxBytes
        let pollInterval = self.pollInterval
        let task = Task {
            var handle = initialSnapshot?.handle
            var identity = initialSnapshot?.identity
            var offset = initialSnapshot?.windowEnd ?? 0
            var boundary = initialSnapshot?.boundary ?? Data()

            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: pollInterval)
                } catch {
                    break
                }
                if Task.isCancelled { break }
                do {
                    let keepGoing = try Self.pollOnce(
                        url: url,
                        maxBytes: maxBytes,
                        handle: &handle,
                        identity: &identity,
                        offset: &offset,
                        boundary: &boundary,
                        continuation: continuation
                    )
                    if !keepGoing { return }
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in
            task.cancel()
        }
        return stream
    }

    private static func pollOnce(
        url: URL,
        maxBytes: Int,
        handle: inout OwnedFD?,
        identity: inout FileIdentity?,
        offset: inout UInt64,
        boundary: inout Data,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) throws -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT {
                if let existing = handle {
                    return try drain(fd: existing.fd, offset: &offset, boundary: &boundary, continuation: continuation)
                }
                return true
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let candidate = OwnedFD(fd)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else {
            throw POSIXError(.EINVAL)
        }
        let candidateIdentity = FileIdentity(device: metadata.st_dev, inode: metadata.st_ino)

        if identity != candidateIdentity {
            if let existing = handle {
                guard try drain(fd: existing.fd, offset: &offset, boundary: &boundary, continuation: continuation)
                else {
                    return false
                }
            }
            handle = candidate
            identity = candidateIdentity
            let newSize = UInt64(max(0, metadata.st_size))
            if newSize > UInt64(maxBytes) {
                offset = try alignedTailStart(fd: candidate.fd, fileSize: newSize, maxBytes: maxBytes)
            } else {
                offset = 0
            }
            boundary = try readBoundary(fd: candidate.fd, offset: offset)
            return try drain(fd: candidate.fd, offset: &offset, boundary: &boundary, continuation: continuation)
        }

        guard let active = handle else { return true }
        var current = stat()
        guard fstat(active.fd, &current) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let currentSize = UInt64(max(0, current.st_size))
        var reset = currentSize < offset
        if !reset && offset > 0 {
            reset = try readBoundary(fd: active.fd, offset: offset) != boundary
        }
        if reset {
            if currentSize > UInt64(maxBytes) {
                offset = try alignedTailStart(fd: active.fd, fileSize: currentSize, maxBytes: maxBytes)
            } else {
                offset = 0
            }
            boundary = try readBoundary(fd: active.fd, offset: offset)
        }
        return try drain(fd: active.fd, offset: &offset, boundary: &boundary, continuation: continuation)
    }

    private static func drain(
        fd: Int32,
        offset: inout UInt64,
        boundary: inout Data,
        continuation: AsyncThrowingStream<Data, Error>.Continuation
    ) throws -> Bool {
        var buffer = [UInt8](repeating: 0, count: readChunkSize)
        while true {
            let bytesRead = pread(fd, &buffer, buffer.count, off_t(offset))
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if bytesRead == 0 {
                boundary = try readBoundary(fd: fd, offset: offset)
                return true
            }
            let chunk = Data(buffer.prefix(bytesRead))
            offset += UInt64(bytesRead)
            switch continuation.yield(chunk) {
            case .enqueued:
                continue
            case .dropped:
                continuation.finish(throwing: SupervisorLogError.slowConsumer)
                return false
            case .terminated:
                return false
            @unknown default:
                return false
            }
        }
    }

    private static func alignedTailStart(fd: Int32, fileSize: UInt64, maxBytes: Int) throws -> UInt64 {
        let rawStart = fileSize - UInt64(maxBytes)
        guard rawStart > 0 else { return 0 }
        let prevByte = try preadAll(fd: fd, offset: rawStart - 1, count: 1)
        if prevByte.first == 0x0A { return rawStart }
        let scanCount = Int(min(UInt64(maxBytes), fileSize - rawStart))
        let sample = try preadAll(fd: fd, offset: rawStart, count: scanCount)
        if let newlineIndex = sample.firstIndex(of: 0x0A), newlineIndex + 1 < sample.count {
            return rawStart + UInt64(newlineIndex + 1)
        }
        return rawStart
    }

    private static func preadAll(fd: Int32, offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var result = Data()
        result.reserveCapacity(count)
        var buffer = [UInt8](repeating: 0, count: min(count, readChunkSize))
        var remaining = count
        var currentOffset = offset
        while remaining > 0 {
            let toRead = min(remaining, buffer.count)
            let bytesRead = pread(fd, &buffer, toRead, off_t(currentOffset))
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if bytesRead == 0 { break }
            result.append(contentsOf: buffer.prefix(bytesRead))
            currentOffset += UInt64(bytesRead)
            remaining -= bytesRead
        }
        return result
    }

    private static func readBoundary(fd: Int32, offset: UInt64) throws -> Data {
        let count = Int(min(offset, UInt64(boundarySize)))
        guard count > 0 else { return Data() }
        return try preadAll(fd: fd, offset: offset - UInt64(count), count: count)
    }

    private static func lineFingerprint(in bytes: [UInt8], startingAt start: Int) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let end = min(bytes.count, start + fingerprintLimit)
        var index = start
        while index < end {
            let byte = bytes[index]
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
            if byte == 0x0A { break }
            index += 1
        }
        return hash
    }

    private static func formatCursor(identity: FileIdentity, offset: UInt64, fingerprint: UInt64) -> String {
        let dev = UInt64(bitPattern: Int64(identity.device))
        let ino = UInt64(identity.inode)
        return "\(dev).\(ino).\(offset).\(String(fingerprint, radix: 16))"
    }

    private static func parseCursor(_ cursor: String) -> (identity: FileIdentity, offset: UInt64, fingerprint: UInt64)?
    {
        let parts = cursor.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
            let devBits = UInt64(parts[0]),
            let ino = UInt64(parts[1]),
            let offset = UInt64(parts[2]),
            let fingerprint = UInt64(parts[3], radix: 16)
        else {
            return nil
        }
        let device = dev_t(truncatingIfNeeded: Int64(bitPattern: devBits))
        let inode = ino_t(truncatingIfNeeded: ino)
        return (FileIdentity(device: device, inode: inode), offset, fingerprint)
    }
}
