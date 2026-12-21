import Darwin
import Foundation

enum SupervisorRestoreJournalError: LocalizedError {
    case invalidDirectory
    case invalidJournal
    case recoveryRequired
    case uncertainCommit

    var errorDescription: String? {
        switch self {
        case .invalidDirectory: "The restore directories cannot be safely committed."
        case .invalidJournal: "The restore journal is invalid."
        case .recoveryRequired: "A restore requires reconciliation before Core can start."
        case .uncertainCommit: "The restore commit requires reconciliation before Core can start."
        }
    }
}

// The runtime must hold its exclusive lifecycle lock and keep Core and the
// restore guest stopped throughout preparation, commit and reconciliation.
// Finalization after a successful restart has the narrower contract below.
struct SupervisorRestoreJournal {
    enum State: Equatable {
        case none
        case building(UUID)
        case prepared(UUID)
        case committing(UUID)
        case swapped(UUID)
        case aborting(UUID)
        case finalizing(UUID)
    }

    private enum Phase: String, Codable {
        case building
        case aborting
        case finalizing
    }

    private struct Identity: Codable, Equatable {
        let device: Int32
        let inode: UInt64
    }

    private struct Record: Codable {
        let version: Int
        let job: UUID
        let parent: Identity?
        let original: Identity
        let candidate: Identity?
        let originalSSL: Identity
        let candidateSSL: Identity?
        let workspace: Identity?
        var phase: Phase?
    }

    private let directory: URL
    private let journalName = "restore-journal.plist"

    init(directory: URL) {
        self.directory = directory
    }

    static func requireClearForStartup(directory: URL, completingRestore job: SupervisorJob? = nil) throws {
        if let job {
            guard job.kind == .restore, job.state == .running,
                try SupervisorRestoreJournal(directory: directory).inspect() == .swapped(job.id)
            else {
                throw SupervisorRestoreJournalError.recoveryRequired
            }
            return
        }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(root) }
        var entry = stat()
        if fstatat(root, "restore-journal.plist", &entry, AT_SYMLINK_NOFOLLOW) == 0 {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // Reserve the workspace before creating any candidate or password-bearing
    // files, so an interrupted attempt can be recognized during recovery.
    func begin(job: UUID) throws {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        guard try readRecord(root: root) == nil else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let original = try openChild("config", parent: root)
        defer { close(original) }
        let ssl = try openChild("ssl", parent: root)
        defer { close(ssl) }
        try checkPrivate(original)
        try checkPrivate(ssl)
        let rootIdentity = try identity(root)
        let originalIdentity = try identity(original)
        let originalSSL = try identity(ssl)
        guard originalIdentity.device == rootIdentity.device, originalSSL.device == rootIdentity.device else {
            throw SupervisorRestoreJournalError.invalidDirectory
        }
        var existing = stat()
        if fstatat(root, parentName(job), &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        guard errno == ENOENT else { throw posixError() }
        try writeRecord(
            Record(
                version: 1, job: job, parent: nil, original: originalIdentity,
                candidate: nil, originalSSL: originalSSL, candidateSSL: nil,
                workspace: nil, phase: .building), root: root)
        guard mkdirat(root, parentName(job), 0o700) == 0 else { throw posixError() }
        let parent = try openChild(parentName(job), parent: root)
        defer { close(parent) }
        try checkPrivate(parent)
        let parentIdentity = try identity(parent)
        guard parentIdentity.device == rootIdentity.device,
            try names(parent).isEmpty
        else {
            throw SupervisorRestoreJournalError.invalidDirectory
        }
        guard fsync(parent) == 0, fsync(root) == 0 else { throw SupervisorRestoreJournalError.uncertainCommit }
        try writeRecord(
            Record(
                version: 1, job: job, parent: parentIdentity, original: originalIdentity,
                candidate: nil, originalSSL: originalSSL, candidateSSL: nil,
                workspace: nil, phase: .building), root: root, replacing: true)
    }

    func checkBuilding(job: UUID, parent: Int32) throws {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        guard let record = try readRecord(root: root), record.job == job,
            record.phase == .building, let expected = record.parent,
            try state(record, root: root) == .building(job),
            try identity(parent) == expected
        else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        try checkPrivate(parent)
    }

    // The candidate must be restored and verified in restore-<job>/candidate.
    // Its parent must contain no other entries. This never mutates live config.
    func prepare(job: UUID) throws {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        guard let building = try readRecord(root: root), building.job == job,
            building.phase == .building, try state(building, root: root) == .building(job)
        else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let original = try openChild("config", parent: root)
        defer { close(original) }
        let parent = try openChild(parentName(job), parent: root)
        defer { close(parent) }
        let candidate = try openChild("candidate", parent: parent)
        defer { close(candidate) }
        try checkPrivate(original)
        try checkPrivate(parent)
        try checkPrivate(candidate)
        guard try names(parent) == ["candidate"] else {
            throw SupervisorRestoreJournalError.invalidDirectory
        }
        let rootIdentity = try identity(root)
        let originalIdentity = try identity(original)
        let workspaceIdentity = try identity(candidate)
        let parentIdentity = try identity(parent)
        guard rootIdentity.device == originalIdentity.device,
            rootIdentity.device == workspaceIdentity.device,
            parentIdentity.device == rootIdentity.device,
            originalIdentity == building.original
        else {
            throw SupervisorRestoreJournalError.invalidDirectory
        }
        for name in [".HA_RESTORE", ".HA_RESTORE_RESULT"] {
            var info = stat()
            if fstatat(candidate, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                throw SupervisorRestoreJournalError.invalidDirectory
            }
            guard errno == ENOENT else { throw posixError() }
        }
        let data = try openChild("homeassistant", parent: candidate)
        defer { close(data) }
        let ssl = try openChild("ssl", parent: candidate)
        defer { close(ssl) }
        try checkPrivate(data)
        try checkPrivate(ssl)
        let candidateIdentity = try identity(data)
        let candidateSSL = try identity(ssl)
        guard candidateIdentity.device == rootIdentity.device, candidateSSL.device == rootIdentity.device,
            candidateIdentity != originalIdentity, candidateSSL != building.originalSSL
        else {
            throw SupervisorRestoreJournalError.invalidDirectory
        }
        guard Set(try names(candidate)) == Set(["homeassistant", "ssl"]) else {
            throw SupervisorRestoreJournalError.invalidDirectory
        }
        for name in [".HA_RESTORE", ".HA_RESTORE_RESULT"] {
            var info = stat()
            if fstatat(data, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                throw SupervisorRestoreJournalError.invalidDirectory
            }
            guard errno == ENOENT else { throw posixError() }
        }
        try syncTree(candidate, device: rootIdentity.device, depth: 0)
        guard fsync(parent) == 0, fsync(root) == 0 else { throw posixError() }
        let record = Record(
            version: 1, job: job, parent: parentIdentity,
            original: originalIdentity, candidate: candidateIdentity, originalSSL: building.originalSSL,
            candidateSSL: candidateSSL, workspace: workspaceIdentity, phase: nil)
        try writeRecord(record, root: root, replacing: true)
    }

    // The journal remains present between swaps, preventing a mixed startup.
    func commit(job: UUID) throws {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        guard let record = try readRecord(root: root), record.job == job else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let current = try state(record, root: root)
        guard current == .prepared(job) || current == .committing(job) || current == .swapped(job) else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let parent = try openChild(parentName(job), parent: root)
        defer { close(parent) }
        guard try identity(parent) == record.parent else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let workspace = try openChild("candidate", parent: parent)
        defer { close(workspace) }
        guard try identity(workspace) == record.workspace else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        if current == .prepared(job) {
            guard renameatx_np(root, "config", workspace, "homeassistant", UInt32(RENAME_SWAP)) == 0 else {
                throw posixError()
            }
        }
        guard fsync(workspace) == 0, fsync(root) == 0 else {
            throw SupervisorRestoreJournalError.uncertainCommit
        }
        if current == .swapped(job) { return }
        guard try state(record, root: root) == .committing(job) else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        guard renameatx_np(root, "ssl", workspace, "ssl", UInt32(RENAME_SWAP)) == 0 else {
            throw posixError()
        }
        guard fsync(workspace) == 0, fsync(root) == 0 else {
            throw SupervisorRestoreJournalError.uncertainCommit
        }
    }

    // This is read-only: callers must explicitly reconcile before Core starts.
    func inspect() throws -> State {
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        guard let record = try readRecord(root: root) else { return .none }
        return try state(record, root: root)
    }

    // The completed job must already be durable, every restore guest stopped,
    // and the lifecycle lock held. Core may be running only on the committed
    // config directory, never on the retained original. Cleanup verifies their
    // identities and traverses only the retained original. Recovery still
    // requires Core to be stopped.
    func finalize(job: SupervisorJob) throws {
        guard job.kind == .restore, job.state == .succeeded else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        guard var record = try readRecord(root: root), record.job == job.id else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let current = try state(record, root: root)
        if current == .swapped(job.id) {
            record.phase = .finalizing
            try writeRecord(record, root: root, replacing: true)
        } else if current != .finalizing(job.id) {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        try removeRetainedOriginal(record, root: root)
        guard unlinkat(root, journalName, 0) == 0 else { throw posixError() }
        guard fsync(root) == 0 else { throw SupervisorRestoreJournalError.uncertainCommit }
    }

    // Call only after the restore guest is confirmed stopped. The live config
    // must still be the original; partially written candidates are disposable.
    func abort(job: SupervisorJob) throws {
        guard job.kind == .restore, job.state != .succeeded else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let root = try openDirectory(directory.path)
        defer { close(root) }
        try checkPrivate(root)
        guard var record = try readRecord(root: root), record.job == job.id else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let current = try state(record, root: root)
        if current == .prepared(job.id) {
            record.phase = .aborting
            try writeRecord(record, root: root, replacing: true)
        } else if current != .building(job.id) && current != .aborting(job.id) {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        try removeWorkspace(record, root: root, removingOriginal: false)
        guard unlinkat(root, journalName, 0) == 0 else { throw posixError() }
        guard fsync(root) == 0 else { throw SupervisorRestoreJournalError.uncertainCommit }
    }

    private func state(_ record: Record, root: Int32) throws -> State {
        guard record.version == 1 else {
            throw SupervisorRestoreJournalError.invalidJournal
        }
        let original = try openChild("config", parent: root)
        defer { close(original) }
        let liveSSL = try openChild("ssl", parent: root)
        defer { close(liveSSL) }
        try checkPrivate(original)
        try checkPrivate(liveSSL)
        if record.phase == .building || record.phase == .aborting {
            guard try identity(original) == record.original, try identity(liveSSL) == record.originalSSL else {
                throw SupervisorRestoreJournalError.recoveryRequired
            }
            if record.phase == .building {
                guard record.candidate == nil, record.candidateSSL == nil, record.workspace == nil else {
                    throw SupervisorRestoreJournalError.invalidJournal
                }
            } else {
                guard record.parent != nil, record.candidate != nil, record.candidateSSL != nil,
                    record.workspace != nil,
                    record.original != record.candidate, record.originalSSL != record.candidateSSL
                else {
                    throw SupervisorRestoreJournalError.invalidJournal
                }
            }
            try checkWorkspace(record, root: root, removingOriginal: false)
            return record.phase == .building ? .building(record.job) : .aborting(record.job)
        }
        guard let candidateIdentity = record.candidate, let candidateSSL = record.candidateSSL,
            record.workspace != nil, record.parent != nil,
            record.original != candidateIdentity, record.originalSSL != candidateSSL
        else {
            throw SupervisorRestoreJournalError.invalidJournal
        }
        if record.phase == .finalizing {
            guard try identity(original) == candidateIdentity, try identity(liveSSL) == candidateSSL else {
                throw SupervisorRestoreJournalError.recoveryRequired
            }
            try checkWorkspace(record, root: root, removingOriginal: true)
            return .finalizing(record.job)
        }
        let parent = try openChild(parentName(record.job), parent: root)
        defer { close(parent) }
        let candidate = try openChild("candidate", parent: parent)
        defer { close(candidate) }
        try checkPrivate(parent)
        try checkPrivate(candidate)
        guard try identity(parent) == record.parent, try identity(candidate) == record.workspace else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let savedConfig = try openChild("homeassistant", parent: candidate)
        defer { close(savedConfig) }
        let savedSSL = try openChild("ssl", parent: candidate)
        defer { close(savedSSL) }
        try checkPrivate(savedConfig)
        try checkPrivate(savedSSL)
        let liveIdentity = try identity(original)
        let savedIdentity = try identity(savedConfig)
        let liveSSLIdentity = try identity(liveSSL)
        let savedSSLIdentity = try identity(savedSSL)
        if liveIdentity == record.original && savedIdentity == candidateIdentity
            && liveSSLIdentity == record.originalSSL && savedSSLIdentity == candidateSSL
        {
            return .prepared(record.job)
        }
        if liveIdentity == candidateIdentity && savedIdentity == record.original
            && liveSSLIdentity == record.originalSSL && savedSSLIdentity == candidateSSL
        {
            return .committing(record.job)
        }
        if liveIdentity == candidateIdentity && savedIdentity == record.original && liveSSLIdentity == candidateSSL
            && savedSSLIdentity == record.originalSSL
        {
            return .swapped(record.job)
        }
        throw SupervisorRestoreJournalError.recoveryRequired
    }

    private func readRecord(root: Int32) throws -> Record? {
        let fd = openat(root, journalName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0, info.st_nlink == 1,
            info.st_size > 0, info.st_size <= 4096
        else {
            throw SupervisorRestoreJournalError.invalidJournal
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 4096 else { throw SupervisorRestoreJournalError.invalidJournal }
        }
        do {
            return try PropertyListDecoder().decode(Record.self, from: data)
        } catch {
            throw SupervisorRestoreJournalError.invalidJournal
        }
    }

    private func writeRecord(_ record: Record, root: Int32, replacing: Bool = false) throws {
        let data = try PropertyListEncoder().encode(record)
        let temporary = ".restore-\(UUID().uuidString.lowercased()).tmp"
        let fd = openat(root, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        do {
            try data.withUnsafeBytes { bytes in
                var written = 0
                while written < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: written), bytes.count - written)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : posixError() }
                    written += count
                }
            }
            guard fcntl(fd, F_FULLFSYNC) == 0 else { throw posixError() }
            let renamed =
                replacing
                ? renameat(root, temporary, root, journalName)
                : renameatx_np(root, temporary, root, journalName, UInt32(RENAME_EXCL))
            guard renamed == 0 else {
                throw posixError()
            }
            guard fsync(root) == 0 else { throw SupervisorRestoreJournalError.uncertainCommit }
        } catch {
            if unlinkat(root, temporary, 0) != 0 && errno != ENOENT { throw posixError() }
            throw error
        }
    }

    private func checkWorkspace(_ record: Record, root: Int32, removingOriginal: Bool) throws {
        let parent = openat(root, parentName(record.job), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if parent < 0 {
            guard errno == ENOENT else { throw posixError() }
            return
        }
        defer { close(parent) }
        try checkPrivate(parent)
        let parentIdentity = try identity(parent)
        guard parentIdentity.device == record.original.device,
            record.parent == nil || parentIdentity == record.parent
        else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let children = try names(parent)
        guard children.isEmpty || children == ["candidate"] else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        guard record.parent != nil else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        if !children.isEmpty {
            let candidate = try openChild("candidate", parent: parent)
            defer { close(candidate) }
            try checkPrivate(candidate)
            let actual = try identity(candidate)
            guard actual.device == record.original.device,
                record.workspace == nil
                    ? actual != record.original && actual != record.originalSSL
                    : actual == record.workspace
            else {
                throw SupervisorRestoreJournalError.recoveryRequired
            }
            if record.workspace != nil {
                guard let newConfig = record.candidate, let newSSL = record.candidateSSL else {
                    throw SupervisorRestoreJournalError.invalidJournal
                }
                guard Set(try names(candidate)).isSubset(of: Set(["homeassistant", "ssl"])) else {
                    throw SupervisorRestoreJournalError.recoveryRequired
                }
                for (name, expected) in [
                    ("homeassistant", removingOriginal ? record.original : newConfig),
                    ("ssl", removingOriginal ? record.originalSSL : newSSL),
                ] {
                    let fd = openat(candidate, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if fd < 0 {
                        guard errno == ENOENT else { throw posixError() }
                        continue
                    }
                    defer { close(fd) }
                    try checkPrivate(fd)
                    guard try identity(fd) == expected else {
                        throw SupervisorRestoreJournalError.recoveryRequired
                    }
                }
            }
        }
    }

    private func removeRetainedOriginal(_ record: Record, root: Int32) throws {
        try removeWorkspace(record, root: root, removingOriginal: true)
    }

    private func removeWorkspace(_ record: Record, root: Int32, removingOriginal: Bool) throws {
        try checkWorkspace(record, root: root, removingOriginal: removingOriginal)
        let parent = openat(root, parentName(record.job), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if parent < 0 {
            guard errno == ENOENT else { throw posixError() }
            return
        }
        defer { close(parent) }
        try checkPrivate(parent)
        let parentIdentity = try identity(parent)
        guard parentIdentity.device == record.original.device,
            record.parent == nil || parentIdentity == record.parent
        else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        let children = try names(parent)
        guard children.isEmpty || children == ["candidate"] else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        if !children.isEmpty {
            let candidate = try openChild("candidate", parent: parent)
            defer { close(candidate) }
            try checkPrivate(candidate)
            let actual = try identity(candidate)
            guard actual.device == record.original.device,
                record.workspace == nil
                    ? actual != record.original && actual != record.originalSSL
                    : actual == record.workspace
            else {
                throw SupervisorRestoreJournalError.recoveryRequired
            }
            try removeContents(candidate, device: actual.device, depth: 0)
            guard unlinkat(parent, "candidate", AT_REMOVEDIR) == 0 else { throw posixError() }
            guard fsync(parent) == 0 else { throw SupervisorRestoreJournalError.uncertainCommit }
        }
        guard unlinkat(root, parentName(record.job), AT_REMOVEDIR) == 0 else { throw posixError() }
        guard fsync(root) == 0 else { throw SupervisorRestoreJournalError.uncertainCommit }
    }

    private func removeContents(_ directory: Int32, device: Int32, depth: Int) throws {
        guard depth <= 128 else { throw SupervisorRestoreJournalError.invalidDirectory }
        for name in try names(directory) {
            var entry = stat()
            guard fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
            guard entry.st_dev == device, entry.st_uid == getuid() else {
                throw SupervisorRestoreJournalError.invalidDirectory
            }
            if entry.st_mode & S_IFMT == S_IFDIR {
                let child = try openChild(name, parent: directory)
                defer { close(child) }
                guard try identity(child) == Identity(device: entry.st_dev, inode: entry.st_ino) else {
                    throw SupervisorRestoreJournalError.recoveryRequired
                }
                try removeContents(child, device: device, depth: depth + 1)
                guard unlinkat(directory, name, AT_REMOVEDIR) == 0 else { throw posixError() }
            } else {
                guard unlinkat(directory, name, 0) == 0 else { throw posixError() }
            }
        }
        guard fsync(directory) == 0 else { throw SupervisorRestoreJournalError.uncertainCommit }
    }

    private func syncTree(_ directory: Int32, device: Int32, depth: Int) throws {
        guard depth <= 128 else { throw SupervisorRestoreJournalError.invalidDirectory }
        for name in try names(directory) {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
            guard info.st_dev == device, info.st_uid == getuid() else {
                throw SupervisorRestoreJournalError.invalidDirectory
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                let child = try openChild(name, parent: directory)
                defer { close(child) }
                guard try identity(child) == Identity(device: info.st_dev, inode: info.st_ino) else {
                    throw SupervisorRestoreJournalError.invalidDirectory
                }
                try syncTree(child, device: device, depth: depth + 1)
            case S_IFREG:
                guard info.st_nlink == 1 else { throw SupervisorRestoreJournalError.invalidDirectory }
                let file = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard file >= 0 else { throw posixError() }
                var opened = stat()
                guard fstat(file, &opened) == 0 else {
                    let error = posixError()
                    close(file)
                    throw error
                }
                guard opened.st_mode & S_IFMT == S_IFREG, opened.st_uid == getuid(),
                    opened.st_nlink == 1, opened.st_dev == info.st_dev,
                    opened.st_ino == info.st_ino
                else {
                    close(file)
                    throw SupervisorRestoreJournalError.invalidDirectory
                }
                let synced = fcntl(file, F_FULLFSYNC)
                let savedErrno = errno
                close(file)
                guard synced == 0 else {
                    errno = savedErrno
                    throw posixError()
                }
            case S_IFLNK:
                break
            default:
                throw SupervisorRestoreJournalError.invalidDirectory
            }
        }
        guard fsync(directory) == 0 else { throw posixError() }
    }

    private func names(_ directory: Int32) throws -> [String] {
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
            guard let entry = readdir(stream) else {
                if errno != 0 { throw posixError() }
                return result
            }
            let capacity = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            if name != "." && name != ".." { result.append(name) }
        }
    }

    private func openDirectory(_ path: String) throws -> Int32 {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        return fd
    }

    private func openChild(_ name: String, parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        return fd
    }

    private func checkPrivate(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw SupervisorRestoreJournalError.invalidDirectory
        }
    }

    private func identity(_ fd: Int32) throws -> Identity {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        return Identity(device: info.st_dev, inode: info.st_ino)
    }

    private func parentName(_ job: UUID) -> String {
        "restore-\(job.uuidString.lowercased())"
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
