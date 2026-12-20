import Darwin
import Foundation

enum SupervisorGuestFenceError: LocalizedError {
    case invalidDirectory
    case invalidRecord
    case rebootRequired
    case recoveryRequired
    case bootIdentityUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidDirectory: "The Supervisor data directory is not private or is invalid."
        case .invalidRecord: "The Supervisor guest safety record is invalid and requires manual attention."
        case .rebootRequired: "A previous Supervisor guest may still be running. Restart the Mac before retrying."
        case .recoveryRequired: "An interrupted Supervisor session requires recovery before starting."
        case .bootIdentityUnavailable: "The current macOS boot session could not be identified."
        }
    }
}

// Keep the runtime's exclusive lock throughout inspection, recovery, and use.
// The record is durable before launching any guest and is removed only after
// all guests are known stopped. A different boot establishes that guests from
// the recorded session cannot still be running.
struct SupervisorGuestFence {
    enum State: Equatable {
        case clear
        case sameBoot
        case previousBoot(UUID)
    }

    private struct Record: Codable {
        let version: Int
        let boot: UUID
    }

    private let directory: URL
    private let boot: UUID
    private let name = "supervisor-guests.plist"

    init(directory: URL, boot: UUID) {
        self.directory = directory
        self.boot = boot
    }

    static func currentBoot() throws -> UUID {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0,
              size > 1, size <= 128 else {
            throw SupervisorGuestFenceError.bootIdentityUnavailable
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0,
              size > 1, size <= buffer.count, buffer[size - 1] == 0,
              let value = UUID(uuidString: String(decoding: buffer[..<(size - 1)], as: UTF8.self)) else {
            throw SupervisorGuestFenceError.bootIdentityUnavailable
        }
        return value
    }

    func inspect() throws -> State {
        let root = try openRoot()
        defer { close(root) }
        guard let record = try read(root) else { return .clear }
        return record.boot == boot ? .sameBoot : .previousBoot(record.boot)
    }

    func begin() throws {
        let root = try openRoot()
        defer { close(root) }
        if let record = try read(root) {
            throw record.boot == boot ? SupervisorGuestFenceError.rebootRequired
                : SupervisorGuestFenceError.recoveryRequired
        }
        let fd = openat(root, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        let data = try PropertyListEncoder().encode(Record(version: 1, boot: boot))
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : posixError() }
                offset += count
            }
        }
        guard fcntl(fd, F_FULLFSYNC) == 0, fsync(root) == 0 else { throw posixError() }
    }

    // Call only after all guests are verified stopped and recovery is complete.
    func clear(expectedBoot: UUID) throws {
        let root = try openRoot()
        defer { close(root) }
        guard let record = try read(root), record.boot == expectedBoot else {
            throw SupervisorGuestFenceError.invalidRecord
        }
        guard unlinkat(root, name, 0) == 0, fsync(root) == 0 else { throw posixError() }
    }

    private func openRoot() throws -> Int32 {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw posixError() }
        var info = stat()
        guard fstat(root, &info) == 0 else {
            let error = posixError()
            close(root)
            throw error
        }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(root)
            throw SupervisorGuestFenceError.invalidDirectory
        }
        return root
    }

    private func read(_ root: Int32) throws -> Record? {
        let fd = openat(root, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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
            throw SupervisorGuestFenceError.invalidRecord
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 4096 else { throw SupervisorGuestFenceError.invalidRecord }
        }
        guard let record = try? PropertyListDecoder().decode(Record.self, from: data),
              record.version == 1 else { throw SupervisorGuestFenceError.invalidRecord }
        return record
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
