import Darwin
import Foundation

enum SupervisorBackupType: String, Codable, Equatable, Sendable {
    case full
    case partial
}

extension CodingUserInfoKey {
    static let supervisorBackupType = CodingUserInfoKey(rawValue: "supervisorBackupType")!
}

enum SupervisorBackupFolder: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case ssl = "ssl"
    case share = "share"
    case media = "media"
    case addonsLocal = "addons/local"
    case addonConfigs = "addon_configs"

    var archiveStem: String {
        switch self {
        case .ssl: "ssl"
        case .share: "share"
        case .media: "media"
        case .addonsLocal: "addons_local"
        case .addonConfigs: "addon_configs"
        }
    }

    var hostRelativePath: [String] {
        switch self {
        case .ssl: ["ssl"]
        case .share: ["share"]
        case .media: ["media"]
        case .addonsLocal: ["addons", "local"]
        case .addonConfigs: ["app_configs"]
        }
    }

    static func fromArchiveStem(_ stem: String) -> SupervisorBackupFolder? {
        allCases.first { $0.archiveStem == stem }
    }

    func url(in directory: URL) -> URL {
        hostRelativePath.reduce(directory) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    func ensureDirectory(in directory: URL) throws -> URL {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw posixError() }
        var current = root
        var openedFDs: [Int32] = [root]
        defer {
            for fd in openedFDs.reversed() { close(fd) }
        }
        var rootInfo = stat()
        guard fstat(root, &rootInfo) == 0, rootInfo.st_uid == getuid(),
            rootInfo.st_mode & 0o077 == 0
        else {
            throw SupervisorBackupStorageError.invalidDirectory
        }
        for component in hostRelativePath {
            if mkdirat(current, component, 0o700) != 0 && errno != EEXIST {
                throw posixError()
            }
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw posixError() }
            openedFDs.append(next)
            var info = stat()
            guard fstat(next, &info) == 0, info.st_uid == getuid(),
                info.st_mode & 0o077 == 0, info.st_dev == rootInfo.st_dev
            else {
                throw SupervisorBackupStorageError.invalidDirectory
            }
            guard fsync(current) == 0 else { throw posixError() }
            current = next
        }
        return url(in: directory)
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
