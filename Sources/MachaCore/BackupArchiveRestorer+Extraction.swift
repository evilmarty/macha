import CBackupArchive
import Darwin
import Foundation

extension BackupArchiveRestorer {
    struct ExtractedResult {
        let size: Int64
        let count: Int
    }

    private struct DirectoryMetadata {
        let components: [String]
        let mode: mode_t
        let mtime: timespec?
    }

    private static let databaseFiles: Set<String> = [
        "home-assistant_v2.db",
        "home-assistant_v2.db-wal",
        "home-assistant_v2.db-shm",
        "home-assistant_v2.db-journal",
    ]

    static func extractInner(
        source: @escaping () throws -> Data?,
        destination: Int32,
        component: String,
        skipDatabase: Bool,
        preserveBackups: Bool,
        maxEntries: Int,
        maxBytes: Int64
    ) throws -> ExtractedResult {
        let stream = RestorerArchiveStream(source: source)
        guard let archive = archive_read_new() else {
            throw Error.invalidArchive("cannot open inner archive")
        }
        defer {
            _ = archive_read_free(archive)
            withExtendedLifetime(stream) {}
        }
        guard archive_read_support_format_tar(archive) == 0,
            archive_read_open(archive, Unmanaged.passUnretained(stream).toOpaque(), nil, restorerArchiveRead, nil) == 0
        else {
            throw stream.error ?? Error.invalidArchive("cannot open inner archive")
        }

        var entries: [String: String] = [:]
        var total: Int64 = 0
        var rootSeen = false
        var directories: [DirectoryMetadata] = []

        while true {
            try Task.checkCancellation()
            var entry: OpaquePointer?
            stream.headerBytes = 0
            stream.readingHeader = true
            let status = archive_read_next_header(archive, &entry)
            stream.readingHeader = false
            if status == 1 { break }
            guard status == 0, let entry, let path = archive_entry_pathname(entry),
                let raw = String(validatingCString: path)
            else {
                throw stream.error ?? Error.invalidArchive("invalid inner entry")
            }
            guard entries.count + (rootSeen ? 1 : 0) < maxEntries else {
                throw Error.invalidArchive("too many entries")
            }
            if raw == "." || raw == "./" {
                guard !rootSeen, archive_entry_filetype(entry) == S_IFDIR,
                    archive_entry_hardlink(entry) == nil
                else {
                    throw Error.invalidArchive("invalid archive root")
                }
                rootSeen = true
                guard archive_read_data_skip(archive) == 0 else {
                    throw stream.error ?? Error.invalidArchive("unreadable entry")
                }
                continue
            }
            let name = try canonical(raw)
            guard entries[name] == nil else { throw Error.invalidArchive("duplicate entry") }
            guard archive_entry_hardlink(entry) == nil else {
                throw Error.invalidArchive("unsupported hard link")
            }
            guard
                component != "homeassistant" || name == "data" || name == "homeassistant.json"
                    || name.hasPrefix("data/")
            else {
                throw Error.invalidArchive("unsupported content")
            }

            let relative: String?
            if component == "homeassistant" {
                if name == "data" || name == "homeassistant.json" {
                    relative = nil
                } else {
                    relative = String(name.dropFirst("data/".count))
                }
            } else {
                relative = name
            }

            let skipped: Bool
            if let relative {
                let lowered = relative.lowercased()
                if component == "homeassistant",
                    lowered == ".ha_restore" || lowered == ".ha_restore_result"
                {
                    throw Error.invalidArchive("reserved restore path")
                }
                if skipDatabase && databaseFiles.contains(relative) {
                    skipped = true
                } else if preserveBackups && (relative == "backups" || relative.hasPrefix("backups/")) {
                    skipped = true
                } else {
                    skipped = false
                }
            } else {
                skipped = true
            }

            let perm = archive_entry_perm(entry) & 0o777
            let mtime: timespec? =
                archive_entry_mtime_is_set(entry) != 0
                ? timespec(tv_sec: archive_entry_mtime(entry), tv_nsec: archive_entry_mtime_nsec(entry))
                : nil

            switch archive_entry_filetype(entry) {
            case S_IFDIR:
                entries[name] = "directory"
                if !skipped, let relative {
                    let parts = relative.split(separator: "/").map(String.init)
                    guard !parts.isEmpty, parts.count <= 1024 else {
                        throw Error.invalidArchive("invalid directory path")
                    }
                    let parentFD = try openParentDirectory(root: destination, components: Array(parts.dropLast()))
                    defer { close(parentFD) }
                    guard mkdirat(parentFD, parts.last!, 0o700) == 0 else { throw posixError() }
                    directories.append(DirectoryMetadata(components: parts, mode: perm, mtime: mtime))
                }
            case S_IFREG:
                entries[name] = "file"
                let size = archive_entry_size(entry)
                guard size >= 0, size <= maxBytes - total else {
                    throw Error.invalidArchive("restore size limit exceeded")
                }
                if !skipped, let relative {
                    let parts = relative.split(separator: "/").map(String.init)
                    guard !parts.isEmpty, parts.count <= 1024 else {
                        throw Error.invalidArchive("invalid file path")
                    }
                    let parentFD = try openParentDirectory(root: destination, components: Array(parts.dropLast()))
                    defer { close(parentFD) }
                    let fileFD = openat(
                        parentFD, parts.last!,
                        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                        perm)
                    guard fileFD >= 0 else { throw posixError() }
                    defer { close(fileFD) }
                    var remaining = size
                    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                    while remaining > 0 {
                        try Task.checkCancellation()
                        let read = archive_read_data(archive, &buffer, min(buffer.count, Int(remaining)))
                        guard read > 0 else {
                            throw stream.error ?? Error.invalidArchive("incomplete file")
                        }
                        try writeAll(fd: fileFD, bytes: buffer, count: read)
                        remaining -= Int64(read)
                    }
                    guard fchmod(fileFD, perm) == 0 else { throw posixError() }
                    if let mtime { try setTimes(fd: fileFD, mtime: mtime) }
                }
                total += size
            case S_IFLNK:
                guard let value = archive_entry_symlink(entry),
                    let target = String(validatingCString: value),
                    !target.isEmpty, !target.hasPrefix("/")
                else {
                    throw Error.invalidArchive("unsafe symbolic link")
                }
                let resolved = resolve(target, relativeTo: name)
                guard component != "homeassistant" || resolved.hasPrefix("data/"),
                    component != "ssl" || (resolved != ".." && !resolved.hasPrefix("../"))
                else {
                    throw Error.invalidArchive("unsafe symbolic link")
                }
                entries[name] = "link"
                if !skipped, let relative {
                    let parts = relative.split(separator: "/").map(String.init)
                    guard !parts.isEmpty, parts.count <= 1024 else {
                        throw Error.invalidArchive("invalid symbolic link path")
                    }
                    let parentFD = try openParentDirectory(root: destination, components: Array(parts.dropLast()))
                    defer { close(parentFD) }
                    guard symlinkat(target, parentFD, parts.last!) == 0 else { throw posixError() }
                }
            default:
                throw Error.invalidArchive("unsupported entry type")
            }
            guard archive_read_data_skip(archive) == 0 else {
                throw stream.error ?? Error.invalidArchive("unreadable entry")
            }
        }
        if let error = stream.error { throw error }
        while try source() != nil { try Task.checkCancellation() }

        for directory in directories.reversed() {
            try Task.checkCancellation()
            let fd = try openParentDirectory(root: destination, components: directory.components)
            defer { close(fd) }
            if let mtime = directory.mtime { try setTimes(fd: fd, mtime: mtime) }
            guard fchmod(fd, directory.mode) == 0 else { throw posixError() }
        }
        return ExtractedResult(size: total, count: entries.count + (rootSeen ? 1 : 0))
    }

    static func copyDirectoryTree(from source: Int32, to destination: Int32, depth: Int) throws {
        try Task.checkCancellation()
        guard depth <= 128 else { throw Error.invalidDirectory }
        for item in try names(source) {
            try Task.checkCancellation()
            var info = stat()
            guard fstatat(source, item, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                let childSource = openat(source, item, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childSource >= 0 else { throw posixError() }
                defer { close(childSource) }
                var actual = stat()
                guard fstat(childSource, &actual) == 0,
                    actual.st_dev == info.st_dev, actual.st_ino == info.st_ino
                else {
                    throw Error.invalidDirectory
                }
                guard mkdirat(destination, item, 0o700) == 0 else { throw posixError() }
                let childDestination = openat(destination, item, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childDestination >= 0 else { throw posixError() }
                defer { close(childDestination) }
                try copyDirectoryTree(from: childSource, to: childDestination, depth: depth + 1)
                try setTimes(fd: childDestination, mtime: actual.st_mtimespec)
                guard fchmod(childDestination, actual.st_mode & 0o777) == 0 else { throw posixError() }
            case S_IFREG:
                let input = openat(source, item, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard input >= 0 else { throw posixError() }
                defer { close(input) }
                var actual = stat()
                guard fstat(input, &actual) == 0, actual.st_mode & S_IFMT == S_IFREG,
                    actual.st_dev == info.st_dev, actual.st_ino == info.st_ino
                else {
                    throw Error.invalidDirectory
                }
                let perm = actual.st_mode & 0o777
                let output = openat(
                    destination, item,
                    O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, perm)
                guard output >= 0 else { throw posixError() }
                defer { close(output) }
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    try Task.checkCancellation()
                    let count = read(input, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count >= 0 else { throw posixError() }
                    if count == 0 { break }
                    try writeAll(fd: output, bytes: buffer, count: count)
                }
                guard fchmod(output, perm) == 0 else { throw posixError() }
                try setTimes(fd: output, mtime: actual.st_mtimespec)
            case S_IFLNK:
                var bytes = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let count = readlinkat(source, item, &bytes, bytes.count)
                guard count > 0, count < bytes.count else { throw Error.invalidDirectory }
                let target = String(bytes: bytes.prefix(count).map { UInt8(bitPattern: $0) }, encoding: .utf8)
                guard let target else { throw Error.invalidDirectory }
                guard symlinkat(target, destination, item) == 0 else { throw posixError() }
            default:
                throw Error.invalidDirectory
            }
        }
    }

    private static func openParentDirectory(root: Int32, components: [String]) throws -> Int32 {
        var fd = dup(root)
        guard fd >= 0 else { throw posixError() }
        for component in components {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { throw posixError() }
            fd = next
        }
        return fd
    }

    private static func writeAll(fd: Int32, bytes: [UInt8], count: Int) throws {
        var offset = 0
        while offset < count {
            let written = bytes.withUnsafeBytes { pointer in
                Darwin.write(fd, pointer.baseAddress!.advanced(by: offset), count - offset)
            }
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { throw posixError() }
            offset += written
        }
    }

    private static func setTimes(fd: Int32, mtime: timespec) throws {
        var times = [mtime, mtime]
        guard futimens(fd, &times) == 0 else { throw posixError() }
    }

    static func canonical(_ path: String) throws -> String {
        guard !path.isEmpty, !path.hasPrefix("/") else {
            throw Error.invalidArchive("invalid entry path")
        }
        var path = path
        while path.hasPrefix("./") { path.removeFirst(2) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0 == "." || $0 == ".." }) else {
            throw Error.invalidArchive("invalid entry path")
        }
        let result = parts.filter { !$0.isEmpty }.joined(separator: "/")
        guard !result.isEmpty else { throw Error.invalidArchive("invalid entry path") }
        return result
    }

    private static func resolve(_ target: String, relativeTo name: String) -> String {
        var parts = name.split(separator: "/").map(String.init)
        _ = parts.popLast()
        for part in target.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                if let last = parts.last, last != ".." { _ = parts.popLast() } else { parts.append("..") }
            } else {
                parts.append(String(part))
            }
        }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    static func openPrivateDirectory(_ directory: URL) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        do {
            try checkPrivate(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func openPrivateChild(_ name: String, parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        do {
            try checkPrivate(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func checkPrivate(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw Error.invalidDirectory
        }
    }

    static func entryExists(_ name: String, parent: Int32) throws -> Bool {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw posixError()
    }

    static func names(_ directory: Int32) throws -> [String] {
        let copied = dup(directory)
        guard copied >= 0 else { throw posixError() }
        guard let stream = fdopendir(copied) else {
            let error = posixError()
            close(copied)
            throw error
        }
        defer { closedir(stream) }
        var result: [String] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw posixError() }
                return result
            }
            let capacity = Int(item.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            if name != "." && name != ".." { result.append(name) }
        }
    }

    static func disjoint(_ first: String, _ second: String) -> Bool {
        first != second && !first.hasPrefix(second + "/") && !second.hasPrefix(first + "/")
    }

    static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
