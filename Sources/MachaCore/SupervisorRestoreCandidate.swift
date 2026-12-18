import Darwin
import Foundation

enum SupervisorRestoreCandidateError: LocalizedError {
    case invalidDirectory
    case unsafePreservedEntry
    case pendingNativeRestore

    var errorDescription: String? {
        switch self {
        case .invalidDirectory: "The restore candidate directories are not private or on one filesystem."
        case .unsafePreservedEntry: "A file that must be preserved cannot be copied safely."
        case .pendingNativeRestore: "The existing configuration contains an unresolved Home Assistant restore."
        }
    }
}

enum SupervisorRestoreCandidate {
    // The caller must hold the runtime lifecycle lock and have stopped Core.
    // A failed attempt leaves its private workspace for explicit recovery.
    static func prepare(directory: URL, job: UUID, preserveDatabase: Bool) throws -> URL {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        let wrapper = try openChild("config", parent: root)
        defer { close(wrapper) }
        try checkPrivate(wrapper)
        let separated = try SupervisorConfigurationLayout.configuration(directory: directory).lastPathComponent == "homeassistant"
        let source = separated ? try openChild("homeassistant", parent: wrapper) : dup(wrapper)
        guard source >= 0 else { throw posixError() }
        defer { close(source) }
        try checkPrivate(source)
        let rootInfo = try info(root)
        guard try info(source).st_dev == rootInfo.st_dev else {
            throw SupervisorRestoreCandidateError.invalidDirectory
        }
        for name in [".HA_RESTORE", ".HA_RESTORE_RESULT"] {
            if try entry(name, parent: source) != nil {
                throw SupervisorRestoreCandidateError.pendingNativeRestore
            }
        }

        let parentName = "restore-\(job.uuidString.lowercased())"
        let parent = try openChild(parentName, parent: root)
        defer { close(parent) }
        try checkPrivate(parent)
        try SupervisorRestoreJournal(directory: directory).checkBuilding(job: job, parent: parent)
        guard try info(parent).st_dev == rootInfo.st_dev, try names(parent).isEmpty else {
            throw SupervisorRestoreCandidateError.invalidDirectory
        }
        guard mkdirat(parent, "candidate", 0o700) == 0 else { throw posixError() }
        let candidateWrapper = try openChild("candidate", parent: parent)
        defer { close(candidateWrapper) }
        if separated {
            guard mkdirat(candidateWrapper, "homeassistant", 0o700) == 0,
                  mkdirat(candidateWrapper, ".macha-ssl", 0o700) == 0 else { throw posixError() }
        }
        let candidate = separated ? try openChild("homeassistant", parent: candidateWrapper) : dup(candidateWrapper)
        guard candidate >= 0 else { throw posixError() }
        defer { close(candidate) }
        guard try info(parent).st_dev == rootInfo.st_dev,
              try info(candidate).st_dev == rootInfo.st_dev else {
            throw SupervisorRestoreCandidateError.invalidDirectory
        }

        if try entry("backups", parent: source) != nil {
            try validatePreserved("backups", parent: source, device: rootInfo.st_dev, depth: 0)
            let sourcePath = try SupervisorConfigurationLayout.configuration(directory: directory)
                .appendingPathComponent("backups").path
            let candidatePath = directory.appendingPathComponent("\(parentName)/candidate")
            let destinationPath = (separated ? candidatePath.appendingPathComponent("homeassistant") : candidatePath)
                .appendingPathComponent("backups").path
            let flags = UInt32(COPYFILE_ALL | COPYFILE_ACL | COPYFILE_RECURSIVE
                               | COPYFILE_CLONE | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST)
            guard copyfile(sourcePath, destinationPath, nil, flags) == 0 else { throw posixError() }
        }
        if preserveDatabase {
            for name in ["home-assistant_v2.db", "home-assistant_v2.db-wal"] {
                try copyDatabase(name, source: source, destination: candidate, device: rootInfo.st_dev)
            }
        }
        guard fsync(candidate) == 0, fsync(candidateWrapper) == 0,
              fsync(parent) == 0, fsync(root) == 0 else { throw posixError() }
        return directory.appendingPathComponent("\(parentName)/candidate", isDirectory: true)
    }

    private static func copyDatabase(_ name: String, source: Int32,
                                     destination: Int32, device: dev_t) throws {
        guard let expected = try entry(name, parent: source) else { return }
        guard expected.st_mode & S_IFMT == S_IFREG, expected.st_dev == device,
              expected.st_uid == getuid() else {
            throw SupervisorRestoreCandidateError.unsafePreservedEntry
        }
        let input = openat(source, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw posixError() }
        defer { close(input) }
        let opened = try info(input)
        guard opened.st_mode & S_IFMT == S_IFREG, opened.st_dev == expected.st_dev,
              opened.st_ino == expected.st_ino, opened.st_uid == getuid() else {
            throw SupervisorRestoreCandidateError.unsafePreservedEntry
        }
        if fclonefileat(input, destination, name, 0) == 0 { return }
        let cloneError = errno
        guard cloneError == ENOTSUP || cloneError == EXDEV || cloneError == EINVAL else {
            throw posixError(cloneError)
        }
        let output = openat(destination, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw posixError() }
        defer { close(output) }
        guard fcopyfile(input, output, nil, UInt32(COPYFILE_ALL)) == 0 else { throw posixError() }
    }

    private static func validatePreserved(_ name: String, parent: Int32,
                                          device: dev_t, depth: Int) throws {
        guard depth <= 128, let entry = try entry(name, parent: parent),
              entry.st_dev == device, entry.st_uid == getuid() else {
            throw SupervisorRestoreCandidateError.unsafePreservedEntry
        }
        switch entry.st_mode & S_IFMT {
        case S_IFREG, S_IFLNK:
            return
        case S_IFDIR:
            let fd = try openChild(name, parent: parent)
            defer { close(fd) }
            let opened = try info(fd)
            guard opened.st_dev == entry.st_dev, opened.st_ino == entry.st_ino else {
                throw SupervisorRestoreCandidateError.unsafePreservedEntry
            }
            for child in try names(fd) {
                try validatePreserved(child, parent: fd, device: device, depth: depth + 1)
            }
        default:
            throw SupervisorRestoreCandidateError.unsafePreservedEntry
        }
    }

    private static func entry(_ name: String, parent: Int32) throws -> stat? {
        var result = stat()
        if fstatat(parent, name, &result, AT_SYMLINK_NOFOLLOW) == 0 { return result }
        if errno == ENOENT { return nil }
        throw posixError()
    }

    private static func info(_ fd: Int32) throws -> stat {
        var result = stat()
        guard fstat(fd, &result) == 0 else { throw posixError() }
        return result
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

    private static func checkPrivate(_ fd: Int32) throws {
        let value = try info(fd)
        guard value.st_uid == getuid(), value.st_mode & 0o077 == 0 else {
            throw SupervisorRestoreCandidateError.invalidDirectory
        }
    }

    private static func posixError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
