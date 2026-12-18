import Darwin
import Foundation

enum BackupArchiveSource {
    enum Error: LocalizedError {
        case invalidSource
        case unsafeLink
        case unsupportedFile
        case changed
        case tooDeep

        var errorDescription: String? {
            switch self {
            case .invalidSource: "The backup source is invalid."
            case .unsafeLink: "The backup source contains an unsafe symbolic link."
            case .unsupportedFile: "The backup source contains an unsupported file type."
            case .changed: "A backup source file changed while it was being read."
            case .tooDeep: "The backup source directory hierarchy is too deep."
            }
        }
    }

    static func add(directory: Int32, name: String, excludeDatabase: Bool,
                    excludeConfigurationPaths: Bool, to archive: BackupTarWriter) throws {
        var root = stat()
        guard fstat(directory, &root) == 0, root.st_mode & S_IFMT == S_IFDIR else {
            throw Error.invalidSource
        }
        try archive.header(name: name, info: root)
        try walk(root: directory, current: directory, relative: [], archiveName: name,
                 excludeDatabase: excludeDatabase, excludeConfigurationPaths: excludeConfigurationPaths, archive: archive)
    }

    private static func walk(root: Int32, current: Int32, relative: [String], archiveName: String,
                             excludeDatabase: Bool, excludeConfigurationPaths: Bool,
                             archive: BackupTarWriter) throws {
        try Task.checkCancellation()
        guard relative.count <= 1024 else { throw Error.tooDeep }
        let copied = dup(current)
        guard copied >= 0 else { throw posix() }
        guard let directory = fdopendir(copied) else {
            let failure = posix()
            close(copied)
            throw failure
        }
        defer { closedir(directory) }
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(directory) else {
                if errno != 0 { throw posix() }
                break
            }
            let filename = withUnsafePointer(to: &item.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(item.pointee.d_namlen) + 1) {
                    String(validatingCString: $0)
                }
            }
            guard let filename else { throw Error.invalidSource }
            if filename == "." || filename == ".." { continue }
            let path = relative + [filename]
            if excludeConfigurationPaths && excluded(path, database: excludeDatabase) { continue }
            var info = stat()
            guard fstatat(current, filename, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw posix() }
            let member = archiveName == "." ? "./" + path.joined(separator: "/") :
                archiveName + "/" + path.joined(separator: "/")
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                let fd = openat(current, filename, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw posix() }
                defer { close(fd) }
                var actual = stat()
                guard fstat(fd, &actual) == 0, actual.st_dev == info.st_dev, actual.st_ino == info.st_ino else {
                    throw Error.changed
                }
                try archive.header(name: member, info: actual)
                try walk(root: root, current: fd, relative: path, archiveName: archiveName,
                         excludeDatabase: excludeDatabase, excludeConfigurationPaths: excludeConfigurationPaths,
                         archive: archive)
            case S_IFREG:
                let fd = openat(current, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw posix() }
                defer { close(fd) }
                var actual = stat()
                guard fstat(fd, &actual) == 0, actual.st_mode & S_IFMT == S_IFREG,
                      actual.st_dev == info.st_dev, actual.st_ino == info.st_ino, actual.st_size >= 0 else {
                    throw Error.changed
                }
                try archive.header(name: member, info: actual)
                var remaining = actual.st_size
                var bytes = [UInt8](repeating: 0, count: 64 * 1024)
                while remaining > 0 {
                    try Task.checkCancellation()
                    let count = read(fd, &bytes, min(bytes.count, Int(remaining)))
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw Error.changed }
                    try archive.data(Data(bytes.prefix(count)))
                    remaining -= Int64(count)
                }
            case S_IFLNK:
                let target = try readLink(parent: current, name: filename)
                try checkLink(root: root, parent: relative, target: target)
                try archive.header(name: member, info: info, symlink: target)
            default:
                throw Error.unsupportedFile
            }
        }
    }

    private static func excluded(_ path: [String], database: Bool) -> Bool {
        guard let first = path.first, let last = path.last else { return false }
        if first == ".macha-ssl" { return true }
        if last == ".DS_Store" || (path.count > 1 && path[path.count - 2] == "__pycache__") { return true }
        if path.count == 1 {
            if [".HA_RESTORE", "OZW_Log.txt"].contains(first) ||
                first.hasSuffix(".db-shm") || first.hasSuffix(".log") ||
                first.range(of: ".log.") != nil { return true }
            if database && ["home-assistant_v2.db", "home-assistant_v2.db-wal"].contains(first) { return true }
        }
        if path.count == 2 {
            if ["backups", "tmp_backups"].contains(first) && last.hasSuffix(".tar") { return true }
            if ["tts", ".cache"].contains(first) { return true }
        }
        return false
    }

    private static func readLink(parent: Int32, name: String) throws -> String {
        var bytes = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlinkat(parent, name, &bytes, bytes.count)
        guard count > 0, count < bytes.count else { throw Error.unsafeLink }
        let content = bytes.prefix(count).map { UInt8(bitPattern: $0) }
        guard let result = String(bytes: content, encoding: .utf8), !result.hasPrefix("/") else {
            throw Error.unsafeLink
        }
        return result
    }

    private static func checkLink(root: Int32, parent: [String], target: String) throws {
        var components = parent
        var pending = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var links = 0
        var processed = 0
        while !pending.isEmpty {
            try Task.checkCancellation()
            processed += 1
            guard processed <= 4096, pending.count <= 4096 else { throw Error.unsafeLink }
            let component = pending.removeFirst()
            if component == "." { continue }
            if component == ".." {
                guard !components.isEmpty else { throw Error.unsafeLink }
                components.removeLast()
                continue
            }
            let parentFD = try openDirectory(root: root, components: components)
            defer { close(parentFD) }
            var info = stat()
            guard fstatat(parentFD, component, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Error.unsafeLink }
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                links += 1
                guard links <= 40 else { throw Error.unsafeLink }
                let replacement = try readLink(parent: parentFD, name: component)
                pending = replacement.split(separator: "/", omittingEmptySubsequences: true).map(String.init) + pending
            case S_IFDIR:
                components.append(component)
            case S_IFREG:
                guard pending.isEmpty else { throw Error.unsafeLink }
                return
            default:
                throw Error.unsafeLink
            }
        }
        throw Error.unsafeLink
    }

    private static func openDirectory(root: Int32, components: [String]) throws -> Int32 {
        var fd = dup(root)
        guard fd >= 0 else { throw posix() }
        for component in components {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { throw Error.unsafeLink }
            fd = next
        }
        return fd
    }

    private static func posix() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
