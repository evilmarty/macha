import CBackupArchive
import Darwin
import Foundation

private final class BackupTarSink {
    let write: (Data) throws -> Void
    var error: (any Error)?

    init(write: @escaping (Data) throws -> Void) {
        self.write = write
    }
}

private func backupTarWrite(_ archive: OpaquePointer?, _ context: UnsafeMutableRawPointer?,
                            _ bytes: UnsafeRawPointer?, _ count: Int) -> Int {
    guard let context, let bytes else { return -1 }
    let sink = Unmanaged<BackupTarSink>.fromOpaque(context).takeUnretainedValue()
    do {
        try sink.write(Data(bytes: bytes, count: count))
        return count
    } catch {
        sink.error = error
        return -1
    }
}

final class BackupTarWriter {
    enum Error: LocalizedError {
        case archiveFailure

        var errorDescription: String? { "The compressed backup archive could not be written." }
    }

    private let archive: OpaquePointer
    private let sink: BackupTarSink
    private var closed = false

    init(compressed: Bool = true, write: @escaping (Data) throws -> Void) throws {
        guard let archive = archive_write_new() else { throw Error.archiveFailure }
        self.archive = archive
        sink = BackupTarSink(write: write)
        guard archive_write_set_format_pax_restricted(archive) == 0,
              (!compressed || archive_write_add_filter_gzip(archive) == 0),
              archive_write_open(archive, Unmanaged.passUnretained(sink).toOpaque(),
                                 nil, backupTarWrite, nil) == 0 else {
            _ = archive_write_free(archive)
            throw sink.error ?? Error.archiveFailure
        }
    }

    deinit {
        _ = archive_write_free(archive)
        withExtendedLifetime(sink) {}
    }

    func header(name: String, info: stat, symlink: String? = nil) throws {
        try Task.checkCancellation()
        guard let entry = archive_entry_new() else { throw Error.archiveFailure }
        defer { archive_entry_free(entry) }
        archive_entry_set_pathname(entry, name)
        archive_entry_set_filetype(entry, UInt32(info.st_mode & S_IFMT))
        archive_entry_set_perm(entry, mode_t(info.st_mode & 0o777))
        archive_entry_set_uid(entry, Int64(info.st_uid))
        archive_entry_set_gid(entry, Int64(info.st_gid))
        archive_entry_set_mtime(entry, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        archive_entry_set_size(entry, info.st_mode & S_IFMT == S_IFREG ? info.st_size : 0)
        if let symlink { archive_entry_set_symlink(entry, symlink) }
        guard archive_write_header(archive, entry) == 0 else { throw sink.error ?? Error.archiveFailure }
    }

    func data(_ data: Data) throws {
        try Task.checkCancellation()
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = archive_write_data(archive, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                guard count > 0 else { throw sink.error ?? Error.archiveFailure }
                offset += count
            }
        }
    }

    func finish() throws {
        guard !closed else { throw Error.archiveFailure }
        let result = archive_write_close(archive)
        closed = true
        guard result == 0 else { throw sink.error ?? Error.archiveFailure }
    }
}
