import Darwin
import Foundation

enum SupervisorUploadFileError: Error {
    case invalidDirectory
    case invalidFile
    case inUse
}

final class SupervisorUploadDirectory: @unchecked Sendable {
    fileprivate let fd: Int32

    init(directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let error = Self.posixError()
            close(fd)
            throw error
        }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw SupervisorUploadFileError.invalidDirectory
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error: any Error = errno == EWOULDBLOCK ? SupervisorUploadFileError.inUse : Self.posixError()
            close(fd)
            throw error
        }
        do {
            try Self.removeOrphans(directory: fd)
        } catch {
            close(fd)
            throw error
        }
        self.fd = fd
    }

    deinit { close(fd) }

    func create() throws -> SupervisorUploadFile {
        let name = ".upload-\(UUID().uuidString.lowercased()).tmp"
        let file = openat(fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Self.posixError() }
        return SupervisorUploadFile(directory: self, name: name, fd: file)
    }

    private static func removeOrphans(directory: Int32) throws {
        let scan = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard scan >= 0 else { throw posixError() }
        guard let stream = fdopendir(scan) else {
            let error = posixError()
            close(scan)
            throw error
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw posixError() }
                return
            }
            let length = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: length) { String(cString: $0) }
            }
            guard name.hasPrefix(".upload-"), name.hasSuffix(".tmp") else { continue }
            let identifier = String(name.dropFirst(".upload-".count).dropLast(".tmp".count))
            guard let id = UUID(uuidString: identifier), id.uuidString.lowercased() == identifier else {
                continue
            }
            let file = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { throw posixError() }
            defer { close(file) }
            var opened = stat()
            var current = stat()
            guard fstat(file, &opened) == 0,
                fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            else {
                throw posixError()
            }
            guard opened.st_mode & S_IFMT == S_IFREG, opened.st_uid == getuid(),
                opened.st_mode & 0o077 == 0, opened.st_nlink == 1,
                opened.st_dev == current.st_dev, opened.st_ino == current.st_ino
            else {
                throw SupervisorUploadFileError.invalidFile
            }
            guard unlinkat(directory, name, 0) == 0 else { throw posixError() }
        }
    }

    fileprivate static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

final class SupervisorUploadFile: @unchecked Sendable {
    private let directory: SupervisorUploadDirectory
    private let name: String
    private let fd: Int32
    private let lock = NSLock()
    private var sealed = false

    fileprivate init(directory: SupervisorUploadDirectory, name: String, fd: Int32) {
        self.directory = directory
        self.name = name
        self.fd = fd
    }

    deinit {
        var opened = stat()
        var current = stat()
        if fstat(fd, &opened) == 0,
            fstatat(directory.fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0
        {
            if opened.st_dev == current.st_dev && opened.st_ino == current.st_ino {
                if unlinkat(directory.fd, name, 0) != 0 && errno != ENOENT {
                    UnifiedLogging.supervisor.error("unable to remove staged Supervisor upload")
                }
            } else {
                UnifiedLogging.supervisor.warning("staged Supervisor upload was replaced")
            }
        } else if errno != ENOENT {
            UnifiedLogging.supervisor.error("unable to verify staged Supervisor upload")
        }
        close(fd)
    }

    func write(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !sealed else { throw SupervisorUploadFileError.invalidFile }
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: written), bytes.count - written)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : SupervisorUploadDirectory.posixError() }
                written += count
            }
        }
    }

    func seal() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !sealed else { throw SupervisorUploadFileError.invalidFile }
        var opened = stat()
        var current = stat()
        guard fstat(fd, &opened) == 0,
            fstatat(directory.fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0
        else {
            throw SupervisorUploadDirectory.posixError()
        }
        guard opened.st_mode & S_IFMT == S_IFREG, opened.st_uid == getuid(),
            opened.st_mode & 0o077 == 0, opened.st_nlink == 1, opened.st_size > 0,
            opened.st_dev == current.st_dev, opened.st_ino == current.st_ino
        else {
            throw SupervisorUploadFileError.invalidFile
        }
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw SupervisorUploadDirectory.posixError() }
        sealed = true
    }

    func openForReading() throws -> FileHandle {
        lock.lock()
        defer { lock.unlock() }
        guard sealed else { throw SupervisorUploadFileError.invalidFile }
        let reader = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard reader >= 0 else { throw SupervisorUploadDirectory.posixError() }
        var opened = stat()
        var original = stat()
        guard fstat(reader, &opened) == 0, fstat(fd, &original) == 0 else {
            let error = SupervisorUploadDirectory.posixError()
            close(reader)
            throw error
        }
        guard opened.st_mode & S_IFMT == S_IFREG, opened.st_uid == getuid(),
            opened.st_nlink == 1, opened.st_dev == original.st_dev, opened.st_ino == original.st_ino
        else {
            close(reader)
            throw SupervisorUploadFileError.invalidFile
        }
        return FileHandle(fileDescriptor: reader, closeOnDealloc: true)
    }
}
