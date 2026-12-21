import Containerization
import Darwin
import Foundation

enum SupervisorSharedFolders {
    static func journalMount(in directory: URL) throws -> Mount {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw posixError() }
        defer { close(root) }
        var rootInfo = stat()
        guard fstat(root, &rootInfo) == 0, rootInfo.st_uid == getuid(),
            rootInfo.st_mode & 0o077 == 0
        else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
        if mkdirat(root, "journal", 0o700) != 0 && errno != EEXIST { throw posixError() }
        let fd = openat(root, "journal", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid() else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
        guard fsync(root) == 0 else { throw posixError() }
        let source = directory.appendingPathComponent("journal", isDirectory: true)
        return .share(source: source.path, destination: "/var/log/journal", options: ["ro"])
    }

    static func mount(
        _ mapping: SupervisorAppMapping, in directory: URL, slug: String? = nil,
        origins: SharedFolderOrigins = .default
    ) throws -> Mount {
        guard SupervisorAppMapping.validDestination(mapping.destination) else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        let source = try prepare(mapping.folder, in: directory, slug: slug, origins: origins)
        return .share(
            source: source.path, destination: mapping.destination,
            options: mapping.readOnly ? ["ro"] : [])
    }

    static func prepare(
        _ folder: SupervisorAppMapping.Folder, in directory: URL, slug: String? = nil,
        origins: SharedFolderOrigins = .default
    ) throws -> URL {
        guard folder != .data else { throw SupervisorAppRuntimeError.unavailable }
        if let configured = sharedFolder(for: folder), let custom = origins.customURL(for: configured) {
            let validated = try MachaPreferences.validateSharedFolderOrigin(custom, for: configured)
            if folder == .appConfig || folder == .addonConfig {
                guard let slug, SupervisorAppRecord.validSlug(slug) else {
                    throw SupervisorAppRegistryError.invalidRecord
                }
                let fd = open(validated.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw posixError() }
                defer { close(fd) }
                if mkdirat(fd, slug, 0o700) != 0 && errno != EEXIST { throw posixError() }
                let app = openat(fd, slug, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard app >= 0 else { throw posixError() }
                defer { close(app) }
                var appInfo = stat()
                guard fstat(app, &appInfo) == 0, appInfo.st_uid == getuid() else {
                    throw SupervisorAppRegistryError.invalidDirectory
                }
                guard fsync(fd) == 0 else { throw posixError() }
                return validated.appendingPathComponent(slug, isDirectory: true)
            }
            return validated
        }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw posixError() }
        defer { close(root) }
        var rootInfo = stat()
        guard fstat(root, &rootInfo) == 0, rootInfo.st_uid == getuid(),
            rootInfo.st_mode & 0o077 == 0
        else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
        if folder == .config || folder == .homeAssistantConfig {
            return try SupervisorConfigurationLayout.configuration(directory: directory)
        }
        if folder == .backup {
            let backups = openat(root, "backups", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard backups >= 0 else { throw posixError() }
            defer { close(backups) }
            let local = openat(backups, "local", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard local >= 0 else { throw posixError() }
            defer { close(local) }
            for fd in [backups, local] {
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_uid == getuid(),
                    info.st_mode & 0o077 == 0
                else {
                    throw SupervisorAppRegistryError.invalidDirectory
                }
            }
            return directory.appendingPathComponent("backups/local", isDirectory: true)
        }
        if folder == .ssl {
            let ssl = openat(root, "ssl", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard ssl >= 0 else { throw posixError() }
            defer { close(ssl) }
            var sslInfo = stat()
            guard fstat(ssl, &sslInfo) == 0, sslInfo.st_uid == getuid(),
                sslInfo.st_mode & 0o077 == 0
            else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            return directory.appendingPathComponent("ssl", isDirectory: true)
        }
        if folder == .localApps || folder == .addons {
            if mkdirat(root, "addons", 0o700) != 0 && errno != EEXIST { throw posixError() }
            let addonsFD = openat(root, "addons", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard addonsFD >= 0 else { throw posixError() }
            defer { close(addonsFD) }
            var addonsInfo = stat()
            guard fstat(addonsFD, &addonsInfo) == 0, addonsInfo.st_uid == getuid() else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            if mkdirat(addonsFD, "local", 0o700) != 0 && errno != EEXIST { throw posixError() }
            let localFD = openat(addonsFD, "local", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard localFD >= 0 else { throw posixError() }
            defer { close(localFD) }
            var localInfo = stat()
            guard fstat(localFD, &localInfo) == 0, localInfo.st_uid == getuid() else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            guard fsync(addonsFD) == 0, fsync(root) == 0 else { throw posixError() }
            return directory.appendingPathComponent("addons/local", isDirectory: true)
        }
        let publicConfig =
            folder == .allAppConfigs || folder == .allAddonConfigs || folder == .appConfig || folder == .addonConfig
        let name = publicConfig ? "app_configs" : folder.rawValue
        if mkdirat(root, name, 0o700) != 0 && errno != EEXIST { throw posixError() }
        let fd = openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid() else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
        if folder == .appConfig || folder == .addonConfig {
            guard let slug, SupervisorAppRecord.validSlug(slug) else {
                throw SupervisorAppRegistryError.invalidRecord
            }
            if mkdirat(fd, slug, 0o700) != 0 && errno != EEXIST { throw posixError() }
            let app = openat(fd, slug, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard app >= 0 else { throw posixError() }
            defer { close(app) }
            var appInfo = stat()
            guard fstat(app, &appInfo) == 0, appInfo.st_uid == getuid() else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            guard fsync(fd) == 0, fsync(root) == 0 else { throw posixError() }
            return directory.appendingPathComponent(name, isDirectory: true).appendingPathComponent(
                slug, isDirectory: true)
        }
        guard fsync(root) == 0 else { throw posixError() }
        return directory.appendingPathComponent(name, isDirectory: true)
    }

    static func sharedFolder(for folder: SupervisorAppMapping.Folder) -> SharedFolder? {
        switch folder {
        case .media: .media
        case .share: .share
        case .ssl: .ssl
        case .backup: .backup
        case .allAppConfigs, .allAddonConfigs, .appConfig, .addonConfig: .appConfigs
        case .config, .homeAssistantConfig, .localApps, .addons, .data: nil
        }
    }

    static func sharedFolders(for mappings: [SupervisorAppMapping]?) -> Set<SharedFolder> {
        Set((mappings ?? []).compactMap { sharedFolder(for: $0.folder) })
    }

    static func prepareNestedMountpoint(name: String, in parent: URL) throws {
        guard SupervisorMount.validName(name) else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        let dir = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw posixError() }
        defer { close(dir) }
        if mkdirat(dir, name, 0o755) != 0 && errno != EEXIST {
            throw posixError()
        }
        let child = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw posixError() }
        close(child)
    }

    static func removeEmptyNestedMountpoint(name: String, in parent: URL) {
        guard SupervisorMount.validName(name) else { return }
        let dir = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return }
        defer { close(dir) }
        _ = unlinkat(dir, name, AT_REMOVEDIR)
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
