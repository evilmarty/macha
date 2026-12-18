import Darwin
import Foundation

enum SupervisorConfigurationLayout {
    private struct Identity: Codable, Equatable {
        let device: Int32
        let inode: UInt64
    }

    private struct Migration: Codable {
        let version: Int
        let stage: UUID
        let config: Identity
        let ssl: Identity
    }

    private struct Layout: Codable {
        let version: Int
    }

    private static let journal = ".macha-config-migration"
    private static let marker = ".macha-config-layout"

    static func resumeIfNeeded(directory: URL) throws {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        if let migration: Migration = try read(Migration.self, name: journal, parent: root) {
            try resume(migration, root: root)
        }
    }

    // The exclusive runtime lock must be held and all guests must be stopped.
    static func migrate(directory: URL) throws {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        if let migration: Migration = try read(Migration.self, name: journal, parent: root) {
            try resume(migration, root: root)
            return
        }
        if let layout: Layout = try read(Layout.self, name: marker, parent: root) {
            guard layout.version == 1 else { throw SupervisorAppRegistryError.invalidDirectory }
            try validateCurrent(root)
            return
        }
        let config = try openChild("config", parent: root)
        defer { close(config) }
        try checkPrivate(config)
        let ssl = try openChild(".macha-ssl", parent: config)
        defer { close(ssl) }
        try checkPrivate(ssl)
        let rootID = try identity(root)
        let configID = try identity(config)
        let sslID = try identity(ssl)
        guard rootID.device == configID.device, rootID.device == sslID.device else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
        let migration = Migration(version: 1, stage: UUID(), config: configID, ssl: sslID)
        try write(migration, name: journal, parent: root)
        try resume(migration, root: root)
    }

    static func configuration(directory: URL) throws -> URL {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        if try read(Migration.self, name: journal, parent: root) != nil {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        guard let layout: Layout = try read(Layout.self, name: marker, parent: root) else {
            return directory.appendingPathComponent("config", isDirectory: true)
        }
        guard layout.version == 1 else { throw SupervisorAppRegistryError.invalidDirectory }
        try validateCurrent(root)
        return directory.appendingPathComponent("config/homeassistant", isDirectory: true)
    }

    private static func resume(_ migration: Migration, root: Int32) throws {
        guard migration.version == 1 else { throw SupervisorAppRegistryError.invalidDirectory }
        let name = ".macha-config-\(migration.stage.uuidString.lowercased())"
        let live = try childIdentity("config", parent: root)
        let staged = try childIdentity(name, parent: root)
        if live == migration.config {
            if staged == nil {
                guard mkdirat(root, name, 0o700) == 0, fsync(root) == 0 else { throw posixError() }
            }
            let stage = try openChild(name, parent: root)
            defer { close(stage) }
            try checkPrivate(stage)
            guard try names(stage).isEmpty,
                  renameatx_np(root, "config", stage, "homeassistant", UInt32(RENAME_EXCL)) == 0 else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            guard fsync(stage) == 0, fsync(root) == 0 else { throw posixError() }
        } else if live != nil && staged != nil {
            throw SupervisorAppRegistryError.invalidDirectory
        }

        if try childIdentity("config", parent: root) == nil {
            let stage = try openChild(name, parent: root)
            defer { close(stage) }
            try checkPrivate(stage)
            guard try childIdentity("homeassistant", parent: stage) == migration.config else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            let config = try openChild("homeassistant", parent: stage)
            defer { close(config) }
            let nestedSSL = try childIdentity(".macha-ssl", parent: config)
            let stagedSSL = try childIdentity(".macha-ssl", parent: stage)
            if nestedSSL == migration.ssl && stagedSSL == nil {
                guard renameatx_np(config, ".macha-ssl", stage, ".macha-ssl", UInt32(RENAME_EXCL)) == 0 else {
                    throw posixError()
                }
                guard fsync(config) == 0, fsync(stage) == 0 else { throw posixError() }
            } else if nestedSSL != nil || stagedSSL != migration.ssl {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            guard Set(try names(stage)) == Set(["homeassistant", ".macha-ssl"]),
                  renameatx_np(root, name, root, "config", UInt32(RENAME_EXCL)) == 0 else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            guard fsync(root) == 0 else { throw posixError() }
        }

        guard try childIdentity(name, parent: root) == nil else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
        let wrapper = try openChild("config", parent: root)
        defer { close(wrapper) }
        try checkPrivate(wrapper)
        guard try childIdentity("homeassistant", parent: wrapper) == migration.config,
              try childIdentity(".macha-ssl", parent: wrapper) == migration.ssl else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
        if let layout: Layout = try read(Layout.self, name: marker, parent: root) {
            guard layout.version == 1 else { throw SupervisorAppRegistryError.invalidDirectory }
        } else {
            try write(Layout(version: 1), name: marker, parent: root)
        }
        guard unlinkat(root, journal, 0) == 0, fsync(root) == 0 else { throw posixError() }
    }

    private static func validateCurrent(_ root: Int32) throws {
        let wrapper = try openChild("config", parent: root)
        defer { close(wrapper) }
        try checkPrivate(wrapper)
        for name in ["homeassistant", ".macha-ssl"] {
            let fd = try openChild(name, parent: wrapper)
            defer { close(fd) }
            try checkPrivate(fd)
        }
    }

    private static func childIdentity(_ name: String, parent: Int32) throws -> Identity? {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        defer { close(fd) }
        try checkPrivate(fd)
        return try identity(fd)
    }

    private static func identity(_ fd: Int32) throws -> Identity {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw posixError() }
        return Identity(device: value.st_dev, inode: value.st_ino)
    }

    private static func checkPrivate(_ fd: Int32) throws {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw posixError() }
        guard value.st_uid == getuid(), value.st_mode & 0o077 == 0 else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
    }

    private static func openDirectory(_ path: String) throws -> Int32 {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        return fd
    }

    private static func openChild(_ name: String, parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        return fd
    }

    private static func names(_ directory: Int32) throws -> [String] {
        let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        guard let stream = fdopendir(fd) else {
            let error = posixError()
            close(fd)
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

    private static func read<T: Decodable>(_ type: T.Type, name: String, parent: Int32) throws -> T? {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= 4096 else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        var offset = 0
        while offset < bytes.count {
            let remaining = bytes.count - offset
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: offset), remaining) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw SupervisorAppRegistryError.invalidDirectory }
            offset += count
        }
        do { return try JSONDecoder().decode(type, from: Data(bytes)) }
        catch { throw SupervisorAppRegistryError.invalidDirectory }
    }

    private static func write<T: Encodable>(_ value: T, name: String, parent: Int32) throws {
        let temporary = ".macha-layout-\(UUID().uuidString.lowercased()).tmp"
        let fd = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        do {
            let data = try JSONEncoder().encode(value)
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw posixError() }
                    offset += count
                }
            }
            guard fcntl(fd, F_FULLFSYNC) == 0 else { throw posixError() }
            guard renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0,
                  fsync(parent) == 0 else { throw posixError() }
        } catch {
            if unlinkat(parent, temporary, 0) != 0 && errno != ENOENT { throw posixError() }
            throw error
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
