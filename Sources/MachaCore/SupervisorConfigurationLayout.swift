import Darwin
import Foundation

enum SupervisorConfigurationLayout {
    static func configuration(directory: URL) throws -> URL {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw posixError() }
        defer { close(root) }
        try checkPrivate(root)
        for name in ["config", "ssl"] {
            let fd = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw posixError() }
            defer { close(fd) }
            try checkPrivate(fd)
        }
        return directory.appendingPathComponent("config", isDirectory: true)
    }

    private static func checkPrivate(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
