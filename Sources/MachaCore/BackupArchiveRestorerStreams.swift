import CBackupArchive
import Foundation

final class RestorerOuterSource {
    let archive: OpaquePointer
    private(set) var remaining: Int64

    init(archive: OpaquePointer, remaining: Int64) {
        self.archive = archive
        self.remaining = remaining
    }

    func next() throws -> Data? {
        if remaining == 0 { return nil }
        return try read(Int(min(remaining, 64 * 1024)))
    }

    func read(_ count: Int) throws -> Data {
        guard count > 0, Int64(count) <= remaining else {
            throw BackupArchiveRestorer.Error.invalidArchive("invalid member length")
        }
        var buffer = [UInt8](repeating: 0, count: count)
        let actual = archive_read_data(archive, &buffer, count)
        guard actual > 0 else {
            throw BackupArchiveRestorer.Error.invalidArchive("incomplete member")
        }
        remaining -= Int64(actual)
        return Data(buffer.prefix(actual))
    }
}

final class RestorerLimitedStream {
    private let limit: Int64
    private let source: () throws -> Data?
    private var size: Int64 = 0

    init(limit: Int64, source: @escaping () throws -> Data?) {
        self.limit = limit
        self.source = source
    }

    func next() throws -> Data? {
        guard let data = try source() else { return nil }
        guard Int64(data.count) <= limit - size else { throw BackupGzipReader.Error.expandedLimit }
        size += Int64(data.count)
        return data
    }
}

final class RestorerArchiveStream {
    let source: () throws -> Data?
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1_048_576, alignment: 16)
    var error: (any Swift.Error)?
    var readingHeader = true
    var headerBytes = 0

    init(source: @escaping () throws -> Data?) { self.source = source }
    deinit { buffer.deallocate() }
}

let restorerArchiveRead:
    @convention(c) (
        OpaquePointer?, UnsafeMutableRawPointer?,
        UnsafeMutablePointer<UnsafeRawPointer?>?
    ) -> Int = { _, context, output in
        guard let context, let output else { return -1 }
        let stream = Unmanaged<RestorerArchiveStream>.fromOpaque(context).takeUnretainedValue()
        do {
            try Task.checkCancellation()
            var data = try stream.source()
            while let chunk = data, chunk.isEmpty { data = try stream.source() }
            guard let data else { return 0 }
            guard data.count <= 1_048_576 else {
                throw BackupArchiveRestorer.Error.invalidArchive("invalid stream chunk")
            }
            if stream.readingHeader {
                guard data.count <= 16 * 1024 * 1024 - stream.headerBytes else {
                    throw BackupArchiveRestorer.Error.invalidArchive("archive header limit exceeded")
                }
                stream.headerBytes += data.count
            }
            data.copyBytes(to: stream.buffer.assumingMemoryBound(to: UInt8.self), count: data.count)
            output.pointee = UnsafeRawPointer(stream.buffer)
            return data.count
        } catch {
            stream.error = error
            return -1
        }
    }
