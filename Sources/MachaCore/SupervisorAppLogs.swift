import Darwin
import Foundation

enum SupervisorAppLogsError: LocalizedError {
    case reservedName

    var errorDescription: String? { "The app's log name conflicts with a system log." }
}

actor SupervisorAppLogs {
    private let directory: URL
    private let maxBytes: UInt64
    private let generations: Int
    private var stores: [String: SupervisorLog] = [:]

    init(directory: URL, maxBytes: UInt64 = 1_048_576, generations: Int = 3) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        defer { close(fd) }
        try Self.requireSafeDirectory(fd)
        self.directory = directory
        self.maxBytes = maxBytes
        self.generations = generations
    }

    func store(for slug: String) throws -> SupervisorLog {
        guard SupervisorAppRecord.validSlug(slug) else { throw SupervisorAppRegistryError.invalidRecord }
        let parts = slug.split(separator: ".", omittingEmptySubsequences: false)
        if ["core", "supervisor"].contains(String(parts[0])),
           parts.count == 1 || (parts.count == 2 && !parts[1].isEmpty && parts[1].allSatisfy(\.isNumber)) {
            throw SupervisorAppLogsError.reservedName
        }
        if let store = stores[slug] { return store }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw Self.posixError() }
        defer { close(root) }
        try Self.requireSafeDirectory(root)
        let store = try SupervisorLog(directory: directory, appSlug: slug, maxBytes: maxBytes, generations: generations)
        stores[slug] = store
        return store
    }

    private static func requireSafeDirectory(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0 else { throw SupervisorAppRegistryError.invalidDirectory }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
