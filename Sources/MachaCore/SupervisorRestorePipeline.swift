import Containerization
import CryptoKit
import Darwin
import Foundation

enum SupervisorRestorePipeline {
    enum Error: LocalizedError {
        case invalidJob
        case invalidLimits
        case invalidArchive
        case changedArchive
        case unexpectedBackup
        case homeassistantNotInBackup
        case databaseNotInBackup
        case sslNotInBackup
        case folderNotInBackup(String)
        case addonNotInBackup(String)
        case recoveryRequired(String)

        var errorDescription: String? {
            switch self {
            case .invalidJob: "The restore job is not running or does not match the validated archive."
            case .invalidLimits: "The restore limits are invalid."
            case .invalidArchive: "The restore archive is not a private regular file within the size limit."
            case .changedArchive: "The restore archive changed after validation."
            case .unexpectedBackup: "The restore archive does not match the requested backup."
            case .homeassistantNotInBackup: "The restore archive does not contain Home Assistant."
            case .databaseNotInBackup: "The restore archive does not contain a Home Assistant database."
            case .sslNotInBackup: "The restore archive does not contain the SSL folder."
            case .folderNotInBackup(let folder): "The restore archive does not contain the \(folder) folder."
            case .addonNotInBackup(let slug): "The restore archive does not contain the \(slug) app."
            case .recoveryRequired(let message): "Restore recovery is required: \(message)"
            }
        }
    }

    struct ValidatedArchive: Sendable {
        fileprivate let job: UUID
        fileprivate let imageDigest: String
        fileprivate let directory: URL
        fileprivate let password: String?
        fileprivate let maxEntries: Int
        fileprivate let maxBytes: Int64
        fileprivate let maxArchiveBytes: UInt64
        fileprivate let homeassistantPresent: Bool
        fileprivate let databasePresent: Bool
        fileprivate let folders: Set<SupervisorBackupFolder>
        fileprivate let addons: Set<String>
        fileprivate let seal: Seal

        fileprivate func checkScope(
            restoreHomeAssistant: Bool,
            restoreDatabase: Bool,
            folders requestedFolders: Set<SupervisorBackupFolder>,
            addons requestedAddons: Set<String> = []
        ) throws {
            guard !restoreHomeAssistant || homeassistantPresent else { throw Error.homeassistantNotInBackup }
            guard !restoreDatabase || databasePresent else { throw Error.databaseNotInBackup }
            for folder in requestedFolders {
                guard folders.contains(folder) else {
                    if folder == .ssl { throw Error.sslNotInBackup }
                    throw Error.folderNotInBackup(folder.rawValue)
                }
            }
            for addon in requestedAddons {
                guard addons.contains(addon) else { throw Error.addonNotInBackup(addon) }
            }
        }
    }

    struct Seal: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let digest: SHA256.Digest
    }

    struct PreparedArchive: Sendable {
        let archive: ValidatedArchive
        let restoreHomeAssistant: Bool
        let restoreDatabase: Bool
        let restoreFolders: Set<SupervisorBackupFolder>
        let restoreAddons: Set<String>
    }

    static func stageAndValidate(
        job: SupervisorJob, slug: String, options: SupervisorRestoreRequest,
        storage: SupervisorBackupStorage, image: Image,
        currentCoreVersion: String = CoreVersion.minimumSupportedString,
        maxEntries: Int, maxBytes: Int64,
        maxArchiveBytes: UInt64
    ) async throws -> PreparedArchive {
        let stored = try await storage.metadata(slug: slug, location: options.location)
        let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: stored.document)
        let workspace: URL
        do {
            workspace = try await storage.createWorkspace(job: job.id, slug: slug, location: options.location)
        } catch {
            throw Error.recoveryRequired("Restore workspace creation requires reconciliation.")
        }
        do {
            try await storage.stageStoredArchive(job: job.id, slug: slug, location: options.location,
                                                 maxArchiveBytes: maxArchiveBytes)
            let output = workspace.appendingPathComponent("output", isDirectory: true)
            let inspection = try SupervisorBackupMetadataInspector.inspect(
                workspace: output, maxArchiveBytes: maxArchiveBytes)
            guard inspection.metadata.protected == metadata.protected,
                  inspection.seal.size == stored.size,
                  try SupervisorBackupMetadata.compatible(stored.document, inspection.document) else {
                throw Error.changedArchive
            }
            let archive = try await validate(
                job: job, slug: slug, image: image, archive: output,
                password: options.password, currentCoreVersion: currentCoreVersion,
                maxEntries: maxEntries, maxBytes: maxBytes,
                maxArchiveBytes: maxArchiveBytes
            )
            guard archive.seal == inspection.seal else { throw Error.changedArchive }
            let restoreHomeAssistant: Bool
            let restoreDatabase: Bool
            let restoreFolders: Set<SupervisorBackupFolder>
            let restoreAddons: Set<String>
            if options.type == .full {
                restoreHomeAssistant = metadata.homeassistant != nil
                restoreDatabase = metadata.homeassistant?.excludeDatabase == false
                restoreFolders = archive.folders
                restoreAddons = archive.addons
            } else {
                restoreHomeAssistant = options.restoreHomeAssistant
                restoreDatabase = options.restoreHomeAssistant && (metadata.homeassistant?.excludeDatabase == false)
                restoreFolders = Set(options.folders)
                restoreAddons = Set(options.addons)
            }
            try archive.checkScope(restoreHomeAssistant: restoreHomeAssistant,
                                   restoreDatabase: restoreDatabase,
                                   folders: restoreFolders,
                                   addons: restoreAddons)
            try Task.checkCancellation()
            return PreparedArchive(archive: archive,
                                   restoreHomeAssistant: restoreHomeAssistant,
                                   restoreDatabase: restoreDatabase,
                                   restoreFolders: restoreFolders,
                                   restoreAddons: restoreAddons)
        } catch {
            let original = error
            if case Error.recoveryRequired = original { throw original }
            if case SupervisorBackupStorageError.uncertainPublication = original {
                throw Error.recoveryRequired("Restore staging requires reconciliation.")
            }
            do {
                try await storage.discardWorkspace(job: job.id)
            } catch {
                throw Error.recoveryRequired("Restore staging cleanup requires reconciliation.")
            }
            throw original
        }
    }

    // The caller must persist the job and keep the private archive workspace
    // unchanged and exclusively owned until restore or recovery finishes.
    static func validate(
        job: SupervisorJob, slug: String, image: Image, archive: URL, password: String?,
        currentCoreVersion: String = CoreVersion.minimumSupportedString,
        maxEntries: Int, maxBytes: Int64, maxArchiveBytes: UInt64
    ) async throws -> ValidatedArchive {
        guard job.kind == .restore, job.state == .running else { throw Error.invalidJob }
        guard maxEntries > 0, maxBytes >= 0, maxArchiveBytes > 0 else { throw Error.invalidLimits }
        let before = try seal(archive, maximumBytes: maxArchiveBytes)
        let request = try validationInput(password: password, maxEntries: maxEntries, maxBytes: maxBytes)
        guard request.count <= 64 * 1024 else { throw ArchiveHelper.Error.requestTooLarge }
        let imageDigest = try await image.descriptor(for: .current).digest
        let result = try await BackupArchiveValidator.validateWithTimeout(
            workspace: archive, seal: before, password: password,
            maxEntries: maxEntries, maxBytes: maxBytes,
            currentCoreVersion: currentCoreVersion)
        guard result.slug == slug else {
            throw Error.unexpectedBackup
        }
        guard try seal(archive, maximumBytes: maxArchiveBytes) == before else { throw Error.changedArchive }
        return ValidatedArchive(job: job.id, imageDigest: imageDigest, directory: archive,
                                password: password, maxEntries: maxEntries, maxBytes: maxBytes,
                                maxArchiveBytes: maxArchiveBytes,
                                homeassistantPresent: result.homeassistantPresent,
                                databasePresent: result.databasePresent,
                                folders: result.folders, addons: result.addons, seal: before)
    }

    // The caller must hold the lifecycle lock, stop Core (when restoring Core),
    // and reconcile any failure before restarting it.
    static func restore(
        _ validated: ValidatedArchive, job: SupervisorJob, directory: URL,
        restoreHomeAssistant: Bool = true, restoreDatabase: Bool,
        restoreSSL: Bool = false, folders: Set<SupervisorBackupFolder>? = nil,
        addons: Set<String> = [],
        registry: SupervisorAppRegistry? = nil,
        image: Image
    ) async throws {
        let imageDigest = try await image.descriptor(for: .current).digest
        guard job.id == validated.job, job.kind == .restore, job.state == .running,
              imageDigest == validated.imageDigest else { throw Error.invalidJob }
        let requestedFolders = folders ?? (restoreSSL ? [.ssl] : [])
        try validated.checkScope(restoreHomeAssistant: restoreHomeAssistant,
                                 restoreDatabase: restoreDatabase,
                                 folders: requestedFolders,
                                 addons: addons)
        guard try seal(validated.directory, maximumBytes: validated.maxArchiveBytes) == validated.seal else {
            throw Error.changedArchive
        }
        if !restoreHomeAssistant {
            if !requestedFolders.isEmpty {
                try await BackupArchiveRestorer.restoreFoldersWithTimeout(
                    workspace: validated.directory, seal: validated.seal,
                    directory: directory, folders: requestedFolders,
                    password: validated.password,
                    maxEntries: validated.maxEntries, maxBytes: validated.maxBytes
                )
            }
            if !addons.isEmpty {
                try await BackupArchiveRestorer.restoreAddonsWithTimeout(
                    workspace: validated.directory, seal: validated.seal,
                    directory: directory, addons: addons,
                    registry: registry,
                    password: validated.password,
                    maxEntries: validated.maxEntries, maxBytes: validated.maxBytes
                )
            }
            return
        }
        let journal = SupervisorRestoreJournal(directory: directory)
        guard try journal.inspect() == .none else { throw SupervisorRestoreJournalError.recoveryRequired }
        try journal.begin(job: job.id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: directory, job: job.id,
                                                                preserveDatabase: !restoreDatabase)
        try await BackupArchiveRestorer.restoreWithTimeout(
            workspace: validated.directory, seal: validated.seal,
            candidate: candidate, sslSource: directory.appendingPathComponent("ssl"),
            password: validated.password, restoreDatabase: restoreDatabase,
            restoreSSL: requestedFolders.contains(.ssl),
            maxEntries: validated.maxEntries, maxBytes: validated.maxBytes
        )
        let extraFolders = requestedFolders.subtracting([.ssl])
        if !extraFolders.isEmpty {
            try await BackupArchiveRestorer.restoreFoldersWithTimeout(
                workspace: validated.directory, seal: validated.seal,
                directory: directory, folders: extraFolders,
                password: validated.password,
                maxEntries: validated.maxEntries, maxBytes: validated.maxBytes
            )
        }
        if !addons.isEmpty {
            try await BackupArchiveRestorer.restoreAddonsWithTimeout(
                workspace: validated.directory, seal: validated.seal,
                directory: directory, addons: addons,
                registry: registry,
                password: validated.password,
                maxEntries: validated.maxEntries, maxBytes: validated.maxBytes
            )
        }
        guard try seal(validated.directory, maximumBytes: validated.maxArchiveBytes) == validated.seal else {
            throw Error.changedArchive
        }
        try Task.checkCancellation()
        try journal.prepare(job: job.id)
        try journal.commit(job: job.id)
    }

    struct ValidationRequest: Codable {
        let password: String?
        let maxEntries: Int
        let maxBytes: Int64

        enum CodingKeys: String, CodingKey {
            case password
            case maxEntries = "max_entries"
            case maxBytes = "max_bytes"
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(password, forKey: .password)
            try container.encode(maxEntries, forKey: .maxEntries)
            try container.encode(maxBytes, forKey: .maxBytes)
        }
    }

    static func validationInput(password: String?, maxEntries: Int, maxBytes: Int64) throws -> Data {
        guard maxEntries > 0, maxBytes >= 0 else { throw Error.invalidLimits }
        return try JSONEncoder().encode(ValidationRequest(password: password, maxEntries: maxEntries,
                                                          maxBytes: maxBytes))
    }

    static func seal(_ directory: URL, maximumBytes: UInt64) throws -> Seal {
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw posixError() }
        defer { close(parent) }
        var parentInfo = stat()
        guard fstat(parent, &parentInfo) == 0 else { throw posixError() }
        guard parentInfo.st_uid == getuid(), parentInfo.st_mode & 0o077 == 0 else {
            throw Error.invalidArchive
        }
        let fd = openat(parent, "archive.tar", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0 else { throw posixError() }
        guard before.st_mode & S_IFMT == S_IFREG, before.st_uid == getuid(),
              before.st_mode & 0o077 == 0, before.st_nlink == 1, before.st_size > 0,
              UInt64(before.st_size) <= maximumBytes else { throw Error.invalidArchive }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        var countRead: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            if count == 0 { break }
            countRead += UInt64(count)
            guard countRead <= maximumBytes else { throw Error.changedArchive }
            hash.update(data: buffer.prefix(count))
        }
        var after = stat()
        var path = stat()
        guard fstat(fd, &after) == 0,
              fstatat(parent, "archive.tar", &path, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw posixError()
        }
        guard countRead == UInt64(before.st_size),
              after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
              path.st_dev == before.st_dev, path.st_ino == before.st_ino,
              path.st_mode & S_IFMT == S_IFREG, path.st_nlink == 1 else {
            throw Error.changedArchive
        }
        return Seal(device: before.st_dev, inode: before.st_ino, size: before.st_size,
                    digest: hash.finalize())
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
