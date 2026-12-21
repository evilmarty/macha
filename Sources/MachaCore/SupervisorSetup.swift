import Darwin
import Foundation

enum SupervisorSetupError: LocalizedError {
    case invalidDirectory
    case invalidState
    case backupSelectionNotPersisted

    var errorDescription: String? {
        switch self {
        case .invalidDirectory: "The Supervisor setup directory is not private or is invalid."
        case .invalidState: "The Supervisor setup state is invalid and requires manual attention."
        case .backupSelectionNotPersisted: "Core did not persist its initial Supervisor backup selection."
        }
    }
}

enum SupervisorSetup {
    enum State: String, Codable {
        case initializing, ready
    }

    enum Decision: Equatable {
        case existing, initialize, ready
    }

    struct Options: Codable, Equatable, Sendable {
        var timezone: String?
        var country: String?
        var coreVersion: String?
        var coreImageDigest: String?
        var coreBoot: Bool?
        var coreImage: String?
        var corePort: Int?
        var coreSSL: Bool?
        var coreWatchdog: Bool?
        var coreAudioInput: String?
        var coreAudioOutput: String?
        var coreBackupsExcludeDatabase: Bool?
        var coreDuplicateLogFile: Bool?
        var coreRefreshToken: String?
        var channel: String?
        var logging: String?
        var debug: Bool?
        var debugBlock: Bool?
        var autoUpdate: Bool?
        var detectBlockingIO: Bool?
        var featureFlags: [String: Bool]?
        var waitBoot: Int?
    }

    struct GuestFence: Codable, Equatable, Sendable {
        let boot: UUID
        let pid: Int32
        let processStartSec: Int64
        let processStartUsec: Int32
    }

    private struct Record: Codable {
        let version: Int
        let state: State?
        var options: Options?
        var guestFence: GuestFence?
    }

    private static let stateName = "supervisor.plist"
    private static let stateLock = NSLock()
    private static let initialConfiguration = Data("default_config:\nhassio:\n".utf8)

    // The runtime's exclusive lock must remain held for setup and Core startup.
    static func prepare(directory: URL) throws -> Decision {
        try stateLock.withLock {
            let root = try openDirectory(directory.path)
            defer { close(root) }
            try checkPrivate(root)
            let existing = try readRecord(root)
            if let state = existing?.state {
                return state == .ready ? .ready : .initialize
            }
            var config = stat()
            if fstatat(root, "config", &config, AT_SYMLINK_NOFOLLOW) == 0 { return .existing }
            guard errno == ENOENT else { throw posixError() }
            let record = Record(
                version: 1, state: .initializing, options: existing?.options,
                guestFence: existing?.guestFence)
            if existing != nil {
                try replaceRecord(record, root: root)
            } else {
                try createRecord(record, root: root)
            }
            return .initialize
        }
    }

    static func readOptions(directory: URL) throws -> Options {
        try stateLock.withLock {
            let root = try openDirectory(directory.path)
            defer { close(root) }
            try checkPrivate(root)
            return try readRecord(root)?.options ?? Options()
        }
    }

    static func saveOptions(_ options: Options, directory: URL) throws {
        try stateLock.withLock {
            let root = try openDirectory(directory.path)
            defer { close(root) }
            try checkPrivate(root)
            let existing = try readRecord(root)
            var merged = options
            if merged.coreVersion == nil { merged.coreVersion = existing?.options?.coreVersion }
            if merged.coreImageDigest == nil { merged.coreImageDigest = existing?.options?.coreImageDigest }
            let record = Record(
                version: 1, state: existing?.state ?? .ready, options: merged,
                guestFence: existing?.guestFence)
            try replaceRecord(record, root: root)
        }
    }

    static func saveCoreImage(version: String, digest: String, directory: URL) throws {
        try stateLock.withLock {
            let root = try openDirectory(directory.path)
            defer { close(root) }
            try checkPrivate(root)
            let existing = try readRecord(root)
            var options = existing?.options ?? Options()
            options.coreVersion = version
            options.coreImageDigest = digest
            let record = Record(
                version: 1, state: existing?.state ?? .ready, options: options,
                guestFence: existing?.guestFence)
            try replaceRecord(record, root: root)
        }
    }

    static func readGuestFence(directory: URL) throws -> GuestFence? {
        try stateLock.withLock {
            let root = try openDirectory(directory.path)
            defer { close(root) }
            try checkPrivate(root)
            return try readRecord(root)?.guestFence
        }
    }

    static func writeGuestFence(_ fence: GuestFence, directory: URL) throws {
        try stateLock.withLock {
            let root = try openDirectory(directory.path)
            defer { close(root) }
            try checkPrivate(root)
            let existing = try readRecord(root)
            let record = Record(version: 1, state: existing?.state, options: existing?.options, guestFence: fence)
            if existing != nil {
                try replaceRecord(record, root: root)
            } else {
                try createRecord(record, root: root)
            }
        }
    }

    static func clearGuestFence(directory: URL) throws {
        try stateLock.withLock {
            let root = try openDirectory(directory.path)
            defer { close(root) }
            try checkPrivate(root)
            guard let existing = try readRecord(root) else { return }
            if existing.state == nil && existing.options == nil {
                guard unlinkat(root, stateName, 0) == 0, fsync(root) == 0 else { throw posixError() }
                return
            }
            let record = Record(version: 1, state: existing.state, options: existing.options, guestFence: nil)
            try replaceRecord(record, root: root)
        }
    }

    static func prepareConfiguration(directory: URL) throws {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        guard try readRecord(root)?.state == .initializing else { throw SupervisorSetupError.invalidState }
        if mkdirat(root, "config", 0o700) != 0 && errno != EEXIST { throw posixError() }
        let config = openat(root, "config", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard config >= 0 else { throw SupervisorSetupError.invalidDirectory }
        defer { close(config) }
        try checkPrivate(config)
        if mkdirat(root, "ssl", 0o700) != 0 && errno != EEXIST { throw posixError() }
        let ssl = openat(root, "ssl", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard ssl >= 0 else { throw SupervisorSetupError.invalidDirectory }
        defer { close(ssl) }
        try checkPrivate(ssl)
        let name = "configuration.yaml"
        let fd = openat(config, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 {
            defer { close(fd) }
            try write(initialConfiguration, to: fd)
            guard fcntl(fd, F_FULLFSYNC) == 0 else { throw posixError() }
        } else {
            guard errno == EEXIST else { throw posixError() }
            let existing = openat(config, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard existing >= 0 else { throw SupervisorSetupError.invalidState }
            defer { close(existing) }
            var info = stat()
            guard fstat(existing, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_uid == getuid(), info.st_nlink == 1, info.st_size == initialConfiguration.count,
                try read(existing, limit: 4096) == initialConfiguration
            else {
                throw SupervisorSetupError.invalidState
            }
            guard fcntl(existing, F_FULLFSYNC) == 0 else { throw posixError() }
        }
        guard fsync(ssl) == 0, fsync(config) == 0, fsync(root) == 0 else {
            throw posixError()
        }
    }

    // Call only after Core has cleanly stopped and its guest has shut down.
    static func finish(directory: URL) throws {
        try stateLock.withLock {
            let root = try openDirectory(directory.path)
            defer { close(root) }
            try checkPrivate(root)
            guard let existing = try readRecord(root), existing.state == .initializing else {
                throw SupervisorSetupError.invalidState
            }

            let config = open(
                try SupervisorConfigurationLayout.configuration(directory: directory).path,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard config >= 0 else { throw SupervisorSetupError.backupSelectionNotPersisted }
            defer { close(config) }
            try checkPrivate(config)
            let storage = openat(config, ".storage", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard storage >= 0 else { throw SupervisorSetupError.backupSelectionNotPersisted }
            defer { close(storage) }
            let file = openat(storage, "backup", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard file >= 0 else { throw SupervisorSetupError.backupSelectionNotPersisted }
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_uid == getuid(), info.st_nlink == 1,
                info.st_size > 0, info.st_size <= 1_048_576
            else {
                throw SupervisorSetupError.backupSelectionNotPersisted
            }
            let bytes = try read(file, limit: 1_048_576)
            guard let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                value["version"] as? Int == 1, value["minor_version"] as? Int == 9,
                value["key"] as? String == "backup",
                let data = value["data"] as? [String: Any],
                let settings = data["config"] as? [String: Any],
                let create = settings["create_backup"] as? [String: Any],
                let selected = create["agent_ids"] as? [String], selected == ["hassio.local"]
            else {
                throw SupervisorSetupError.backupSelectionNotPersisted
            }
            guard fcntl(file, F_FULLFSYNC) == 0, fsync(storage) == 0,
                fsync(config) == 0
            else { throw posixError() }
            try replaceRecord(
                Record(
                    version: 1, state: .ready, options: existing.options,
                    guestFence: existing.guestFence), root: root)
        }
    }

    private static func openDirectory(_ path: String) throws -> Int32 {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        return fd
    }

    private static func checkPrivate(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw SupervisorSetupError.invalidDirectory
        }
    }

    private static func readRecord(_ root: Int32) throws -> Record? {
        let fd = openat(root, stateName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(), info.st_mode & 0o077 == 0,
            info.st_nlink == 1, info.st_size > 0, info.st_size <= 16_384
        else {
            throw SupervisorSetupError.invalidState
        }
        guard let record = try? PropertyListDecoder().decode(Record.self, from: read(fd, limit: 16_384)),
            record.version == 1
        else { throw SupervisorSetupError.invalidState }
        return record
    }

    private static func createRecord(_ record: Record, root: Int32) throws {
        try writeRecord(record, name: stateName, root: root)
        guard fsync(root) == 0 else { throw posixError() }
    }

    private static func replaceRecord(_ record: Record, root: Int32) throws {
        let temporary = ".supervisor-\(UUID().uuidString.lowercased()).tmp"
        try writeRecord(record, name: temporary, root: root)
        guard renameat(root, temporary, root, stateName) == 0 else {
            let error = posixError()
            guard unlinkat(root, temporary, 0) == 0 else { throw posixError() }
            throw error
        }
        guard fsync(root) == 0 else { throw posixError() }
    }

    private static func writeRecord(_ record: Record, name: String, root: Int32) throws {
        let fd = openat(root, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        let data = try PropertyListEncoder().encode(record)
        try write(data, to: fd)
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw posixError() }
    }

    private static func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : posixError() }
                offset += count
            }
        }
    }

    private static func read(_ fd: Int32, limit: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= limit else { throw SupervisorSetupError.invalidState }
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
