import Darwin
import Foundation

actor SupervisorAppLogs {
    private let directory: URL
    private var stores: [String: LogStore] = [:]

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        defer { close(fd) }
        try Self.requirePrivate(fd)
        self.directory = directory
    }

    func store(for slug: String) throws -> LogStore {
        guard SupervisorAppRecord.validSlug(slug) else { throw SupervisorAppRegistryError.invalidRecord }
        if let store = stores[slug] { return store }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw Self.posixError() }
        defer { close(root) }
        try Self.requirePrivate(root)
        if mkdirat(root, slug, 0o700) != 0 && errno != EEXIST { throw Self.posixError() }
        let app = openat(root, slug, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard app >= 0 else { throw Self.posixError() }
        defer { close(app) }
        try Self.requirePrivate(app)
        let store = try LogStore(directory: directory.appendingPathComponent(slug),
                                 output: { _ in }, fileOutput: { _ in }, fileError: { _ in },
                                 followFile: false, kind: .supervisor)
        stores[slug] = store
        return store
    }

    private static func requirePrivate(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 else { throw SupervisorAppRegistryError.invalidDirectory }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
