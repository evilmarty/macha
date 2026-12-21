import ContainerizationEXT4
import Darwin
import Foundation

struct SupervisorAppData {
    private let directory: URL

    init(directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        defer { close(fd) }
        try Self.requirePrivateDirectory(fd)
        self.directory = directory
    }

    func prepare(_ record: SupervisorAppRecord) throws -> URL {
        guard SupervisorAppRecord.validSlug(record.slug), record.options.count <= 1_048_576,
            (try? JSONSerialization.jsonObject(with: record.options)) is [String: Any]
        else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw Self.posixError() }
        defer { close(root) }
        try Self.requirePrivateDirectory(root)
        if mkdirat(root, record.slug, 0o700) != 0 && errno != EEXIST { throw Self.posixError() }
        let app = openat(root, record.slug, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard app >= 0 else { throw Self.posixError() }
        defer { close(app) }
        try Self.requirePrivateDirectory(app)
        guard fsync(root) == 0 else { throw Self.posixError() }
        try Self.writeOptions(record.options, directory: app)
        return directory.appendingPathComponent(record.slug, isDirectory: true)
    }

    func remove(_ slug: String) throws {
        guard SupervisorAppRecord.validSlug(slug) else { throw SupervisorAppRegistryError.invalidRecord }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw Self.posixError() }
        defer { close(root) }
        try Self.requirePrivateDirectory(root)
        let app = openat(root, slug, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if app < 0 {
            if errno == ENOENT { return }
            throw Self.posixError()
        }
        defer { close(app) }
        try Self.requirePrivateDirectory(app)
        let duplicate = dup(app)
        guard duplicate >= 0 else { throw Self.posixError() }
        guard let contents = fdopendir(duplicate) else {
            let error = Self.posixError()
            close(duplicate)
            throw error
        }
        var names: [String] = []
        do {
            while true {
                errno = 0
                guard let entry = readdir(contents) else {
                    if errno != 0 { throw Self.posixError() }
                    break
                }
                let capacity = Int(entry.pointee.d_namlen) + 1
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                guard name == "options.json" || name == "data.ext4" else {
                    throw SupervisorAppRegistryError.invalidDirectory
                }
                names.append(name)
            }
        } catch {
            closedir(contents)
            throw error
        }
        closedir(contents)
        for name in names {
            var info = stat()
            if fstatat(app, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                throw Self.posixError()
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                info.st_mode & 0o077 == 0, info.st_nlink == 1
            else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
        }
        for name in names {
            guard unlinkat(app, name, 0) == 0 else { throw Self.posixError() }
        }
        guard fsync(app) == 0 else { throw Self.posixError() }
        guard unlinkat(root, slug, AT_REMOVEDIR) == 0 else { throw Self.posixError() }
        guard fsync(root) == 0 else { throw Self.posixError() }
    }

    static func volume(in directory: URL) throws -> URL {
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw posixError() }
        defer { close(parent) }
        try requirePrivateDirectory(parent)
        let name = "data.ext4"
        let url = directory.appendingPathComponent(name)
        var created = false
        let fd = openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 {
            created = true
            close(fd)
        } else if errno != EEXIST {
            throw posixError()
        }
        do {
            if created {
                let formatter = try EXT4.Formatter(
                    .init(url.path), minDiskSize: 1024 * 1024 * 1024,
                    journal: .init(defaultMode: .ordered))
                try formatter.close()
            }
            let disk = openat(parent, name, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard disk >= 0 else { throw posixError() }
            defer { close(disk) }
            var info = stat()
            guard fstat(disk, &info) == 0 else { throw posixError() }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0
            else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            guard fcntl(disk, F_FULLFSYNC) == 0, fsync(parent) == 0 else { throw posixError() }
            return url
        } catch {
            if created && unlinkat(parent, name, 0) != 0 && errno != ENOENT { throw posixError() }
            throw error
        }
    }

    private static func writeOptions(_ data: Data, directory: Int32) throws {
        let name = ".\(UUID().uuidString.lowercased()).tmp"
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        var isOpen = true
        do {
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : posixError() }
                    offset += count
                }
            }
            guard fcntl(fd, F_FULLFSYNC) == 0 else { throw posixError() }
            let closeResult = close(fd)
            isOpen = false
            guard closeResult == 0 else { throw posixError() }
            guard renameat(directory, name, directory, "options.json") == 0,
                fsync(directory) == 0
            else { throw posixError() }
        } catch {
            if isOpen { close(fd) }
            if unlinkat(directory, name, 0) != 0 && errno != ENOENT { throw posixError() }
            throw error
        }
    }

    private static func requirePrivateDirectory(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0
        else { throw SupervisorAppRegistryError.invalidDirectory }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
