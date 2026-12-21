import Darwin
import Foundation

enum SupervisorBackupStorageError: LocalizedError {
    case invalidDirectory
    case invalidName
    case invalidArchive
    case invalidManifest
    case inUse
    case uncertainPublication
    case uncertainDeletion

    var errorDescription: String? {
        switch self {
        case .invalidDirectory: "Backup storage is not a private directory on one filesystem."
        case .invalidName: "The backup identifier is invalid."
        case .invalidArchive: "The staged backup archive is invalid."
        case .invalidManifest: "The backup workspace manifest is invalid."
        case .inUse: "Backup storage is already open."
        case .uncertainPublication: "Backup publication requires recovery."
        case .uncertainDeletion: "Backup deletion requires recovery."
        }
    }
}

actor SupervisorBackupStorage {
    struct MetadataEntry: Sendable {
        let location: SupervisorBackupLocation
        let document: Data
        let size: Int64
    }

    enum Recovery: Equatable {
        case unpublished
        case published(String)
    }

    struct Manifest: Codable, Equatable {
        let version: Int
        let job: UUID
        let slug: String
        let location: SupervisorBackupLocation?
        let metadata: Data?
        let archiveSize: Int64?

        init(
            job: UUID, slug: String, location: SupervisorBackupLocation,
            metadata: Data? = nil, archiveSize: Int64? = nil
        ) {
            version = 1
            self.job = job
            self.slug = slug
            self.location = location == .local ? nil : location
            self.metadata = metadata
            self.archiveSize = archiveSize
        }

        func matches(job: UUID, slug: String, location: SupervisorBackupLocation) -> Bool {
            version == 1 && self.job == job && self.slug == slug
                && (self.location ?? .local) == location
        }
    }

    struct OptionsRecord: Codable {
        let version: Int
        let daysUntilStale: Int
    }

    static let optionsFilename = ".options.plist"
    static let defaultDaysUntilStale = 30

    let rootFD: Int32
    let workFD: Int32
    let localFD: Int32
    let cloudFD: Int32
    private let workURL: URL
    private var uploadsInFlight: Set<UUID> = []
    private var configuredDaysUntilStale: Int
    var mounts: SupervisorMountsEndpoint?

    // The caller must durably create this private directory first.
    init(directory: URL) throws {
        let root = try Self.openDirectory(directory.path)
        var work: Int32 = -1
        var local: Int32 = -1
        var cloud: Int32 = -1
        do {
            try Self.checkDirectory(root)
            guard flock(root, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw SupervisorBackupStorageError.inUse }
                throw Self.posixError()
            }
            work = try Self.childDirectory("work", parent: root)
            local = try Self.childDirectory("local", parent: root)
            cloud = try Self.childDirectory("cloud", parent: root)
            var rootInfo = stat()
            var workInfo = stat()
            var localInfo = stat()
            var cloudInfo = stat()
            guard fstat(root, &rootInfo) == 0, fstat(work, &workInfo) == 0,
                fstat(local, &localInfo) == 0, fstat(cloud, &cloudInfo) == 0
            else { throw Self.posixError() }
            guard rootInfo.st_dev == workInfo.st_dev, rootInfo.st_dev == localInfo.st_dev,
                rootInfo.st_dev == cloudInfo.st_dev
            else {
                throw SupervisorBackupStorageError.invalidDirectory
            }
            let loadedOptions = try Self.readOptionsIfPresent(directory: root)
            guard fsync(root) == 0 else { throw Self.posixError() }
            rootFD = root
            workFD = work
            localFD = local
            cloudFD = cloud
            workURL = directory.appendingPathComponent("work", isDirectory: true)
            configuredDaysUntilStale = loadedOptions?.daysUntilStale ?? Self.defaultDaysUntilStale
        } catch {
            if work >= 0 { close(work) }
            if local >= 0 { close(local) }
            if cloud >= 0 { close(cloud) }
            close(root)
            throw error
        }
    }

    deinit {
        close(workFD)
        close(localFD)
        close(cloudFD)
        close(rootFD)
    }

    func daysUntilStale() -> Int {
        configuredDaysUntilStale
    }

    func setDaysUntilStale(_ days: Int) throws {
        guard days >= 1 else { throw SupervisorBackupStorageError.invalidManifest }
        let record = OptionsRecord(version: 1, daysUntilStale: days)
        let data = try PropertyListEncoder().encode(record)
        let temporary = ".options-\(UUID().uuidString.lowercased()).tmp"
        do {
            try Self.writeNew(data, name: temporary, directory: rootFD)
        } catch {
            _ = unlinkat(rootFD, temporary, 0)
            throw error
        }
        guard renameat(rootFD, temporary, rootFD, Self.optionsFilename) == 0 else {
            let error = Self.posixError()
            _ = unlinkat(rootFD, temporary, 0)
            throw error
        }
        guard fsync(rootFD) == 0 else { throw Self.posixError() }
        configuredDaysUntilStale = days
    }

    func attachMounts(_ mounts: SupervisorMountsEndpoint) {
        self.mounts = mounts
    }

    func defaultBackupLocation() async -> SupervisorBackupLocation {
        guard let mounts,
            let name = await mounts.currentDefaultBackupMount(),
            await mounts.backupMountURL(named: name) != nil
        else {
            return .local
        }
        return .mount(name)
    }

    func reload() async throws {
        _ = try await metadataSnapshot(slug: nil)
    }

    func createWorkspace(job: UUID, slug: String, location: SupervisorBackupLocation = .local) throws -> URL {
        try Self.checkSlug(slug)
        let name = Self.jobName(job)
        guard mkdirat(workFD, name, 0o700) == 0 else { throw Self.posixError() }
        do {
            let fd = try Self.openChild(name, parent: workFD)
            defer { close(fd) }
            let manifest = Manifest(job: job, slug: slug, location: location)
            let encoded = try PropertyListEncoder().encode(manifest)
            try Self.writeNew(encoded, name: "manifest.plist", directory: fd)
            guard mkdirat(fd, "output", 0o700) == 0 else { throw Self.posixError() }
            guard fsync(fd) == 0, fsync(workFD) == 0 else { throw Self.posixError() }
            return workURL.appendingPathComponent(name, isDirectory: true)
        } catch {
            // Leave an incomplete workspace for explicit recovery.
            throw error
        }
    }

    func workspace(job: UUID, slug: String, location: SupervisorBackupLocation = .local) throws -> URL {
        guard !uploadsInFlight.contains(job) else { throw SupervisorBackupStorageError.inUse }
        try Self.checkSlug(slug)
        let name = Self.jobName(job)
        let fd = try Self.openChild(name, parent: workFD)
        defer { close(fd) }
        guard try Self.readManifest(directory: fd).matches(job: job, slug: slug, location: location) else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        return workURL.appendingPathComponent(name, isDirectory: true)
    }

    // Archive validation and the archive guest shutdown must complete first.
    // Any failure here leaves the running job for explicit reconciliation.
    func publish(job: UUID, slug: String, location: SupervisorBackupLocation = .local) async throws {
        guard !uploadsInFlight.contains(job) else { throw SupervisorBackupStorageError.inUse }
        try Self.checkSlug(slug)
        let workspace = try Self.openChild(Self.jobName(job), parent: workFD)
        defer { close(workspace) }
        let manifest = try Self.readManifest(directory: workspace)
        guard manifest.matches(job: job, slug: slug, location: location) else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        let output = try Self.openChild("output", parent: workspace)
        defer { close(output) }
        let archive = openat(output, "archive.tar", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard archive >= 0 else { throw Self.posixError() }
        defer { close(archive) }
        var info = stat()
        guard fstat(archive, &info) == 0 else { throw Self.posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0
        else {
            throw SupervisorBackupStorageError.invalidArchive
        }
        if case .mount(let mountName) = location {
            let mountURL = try await mountDirectoryURL(named: mountName)
            let sourceHandle = FileHandle(fileDescriptor: dup(archive), closeOnDealloc: true)
            try Self.publishStreamToMount(
                sourceHandle: sourceHandle, slug: slug,
                metadata: manifest.metadata, mountURL: mountURL
            )
            guard unlinkat(output, "archive.tar", 0) == 0, fsync(output) == 0 else {
                throw SupervisorBackupStorageError.uncertainPublication
            }
            return
        }
        let destination = directory(for: location)
        guard
            try !Self.names(in: destination).contains(where: {
                location == .local ? Self.parsedSlug(from: $0) == slug : $0.hasPrefix("\(slug)-")
            })
        else {
            throw POSIXError(.EEXIST)
        }
        guard fcntl(archive, F_FULLFSYNC) == 0 else { throw Self.posixError() }
        guard
            renameatx_np(
                output, "archive.tar", destination,
                Self.archiveName(slug: slug, job: job), UInt32(RENAME_EXCL)) == 0
        else {
            throw Self.posixError()
        }
        guard fsync(output) == 0, fsync(destination) == 0 else {
            throw SupervisorBackupStorageError.uncertainPublication
        }
    }

    // Call only after reconciling Core's hooks and stopping the job's guests.
    func recover(job: UUID) async throws -> Recovery {
        guard !uploadsInFlight.contains(job) else { throw SupervisorBackupStorageError.inUse }
        let workspace = try Self.openChild(Self.jobName(job), parent: workFD)
        defer { close(workspace) }
        let manifest = try Self.readManifest(directory: workspace)
        guard manifest.version == 1, manifest.job == job else {
            throw SupervisorBackupStorageError.invalidManifest
        }

        try Self.checkSlug(manifest.slug)
        let location = manifest.location ?? .local
        if case .mount(let mountName) = location {
            guard let mountURL = try? await mountDirectoryURL(named: mountName) else {
                return .unpublished
            }
            let target = mountURL.appendingPathComponent("\(manifest.slug).tar")
            return FileManager.default.fileExists(atPath: target.path) ? .published(manifest.slug) : .unpublished
        }
        let destination = directory(for: location)
        let output = try Self.openChild("output", parent: workspace)
        defer { close(output) }
        let name = Self.archiveName(slug: manifest.slug, job: job)
        let archive = openat(destination, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if archive < 0 {
            if errno == ENOENT { return .unpublished }
            throw Self.posixError()
        }
        defer { close(archive) }
        var info = stat()
        guard fstat(archive, &info) == 0 else { throw Self.posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0
        else {
            throw SupervisorBackupStorageError.invalidArchive
        }
        var staged = stat()
        if fstatat(output, "archive.tar", &staged, AT_SYMLINK_NOFOLLOW) == 0 {
            throw SupervisorBackupStorageError.uncertainPublication
        }
        guard errno == ENOENT else { throw Self.posixError() }
        guard fcntl(archive, F_FULLFSYNC) == 0, fsync(output) == 0, fsync(destination) == 0 else {
            throw SupervisorBackupStorageError.uncertainPublication
        }
        return .published(manifest.slug)
    }

    // A job can be interrupted before its workspace is created. Do not
    // classify a missing workspace as harmless if its archive still exists.
    func recoverIfPresent(job: UUID) async throws -> Recovery? {
        var entry = stat()
        if fstatat(workFD, Self.jobName(job), &entry, AT_SYMLINK_NOFOLLOW) == 0 {
            guard entry.st_mode & S_IFMT == S_IFDIR else { throw SupervisorBackupStorageError.invalidManifest }
            return try await recover(job: job)
        }
        guard errno == ENOENT else { throw Self.posixError() }
        let suffix = "-\(job.uuidString.lowercased()).tar"
        for directory in [localFD, cloudFD] {
            guard try !Self.names(in: directory).contains(where: { $0.hasSuffix(suffix) }) else {
                throw SupervisorBackupStorageError.invalidManifest
            }
        }
        return nil
    }

    func validateRecoveredPublication(job: UUID, slug: String) async throws {
        let workspace = try Self.openChild(Self.jobName(job), parent: workFD)
        defer { close(workspace) }
        let manifest = try Self.readManifest(directory: workspace)
        guard manifest.version == 1, manifest.job == job, manifest.slug == slug else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        _ = try await metadata(slug: slug, location: manifest.location ?? .local)
    }

    // The caller must validate the staged archive before publication.
    func stageUpload(
        job: UUID, slug: String, location: SupervisorBackupLocation,
        upload: SupervisorUploadFile, maxArchiveBytes: UInt64
    ) async throws {
        let reader = try upload.openForReading()
        defer {
            do { try reader.close() } catch {
                UnifiedLogging.supervisor.error("unable to close Supervisor upload reader")
            }
        }
        try await stage(job: job, slug: slug, location: location, reader: reader, maxArchiveBytes: maxArchiveBytes)
    }

    func stageStoredArchive(
        job: UUID, slug: String, location: SupervisorBackupLocation,
        maxArchiveBytes: UInt64
    ) async throws {
        let reader = try await open(slug: slug, location: location)
        defer {
            do { try reader.close() } catch {
                UnifiedLogging.supervisor.error("unable to close Supervisor backup reader")
            }
        }
        try await stage(job: job, slug: slug, location: location, reader: reader, maxArchiveBytes: maxArchiveBytes)
    }

    func stage(
        job: UUID, slug: String, location: SupervisorBackupLocation,
        reader: FileHandle, maxArchiveBytes: UInt64
    ) async throws {
        try Self.checkSlug(slug)
        guard maxArchiveBytes > 0 else { throw SupervisorBackupStorageError.invalidArchive }
        guard uploadsInFlight.insert(job).inserted else { throw SupervisorBackupStorageError.inUse }
        defer { uploadsInFlight.remove(job) }
        let workspace = try Self.openChild(Self.jobName(job), parent: workFD)
        defer { close(workspace) }
        guard try Self.readManifest(directory: workspace).matches(job: job, slug: slug, location: location) else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        let output = try Self.openChild("output", parent: workspace)
        defer { close(output) }
        let file = openat(output, "archive.tar", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Self.posixError() }
        let worker = Task.detached {
            defer { close(file) }
            do {
                var total: UInt64 = 0
                while true {
                    try Task.checkCancellation()
                    guard let chunk = try reader.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
                    guard UInt64(chunk.count) <= maxArchiveBytes - total else {
                        throw SupervisorBackupStorageError.invalidArchive
                    }
                    total += UInt64(chunk.count)
                    try chunk.withUnsafeBytes { bytes in
                        var offset = 0
                        while offset < bytes.count {
                            let count = Darwin.write(
                                file, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                            if count < 0 && errno == EINTR { continue }
                            guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : Self.posixError() }
                            offset += count
                        }
                    }
                }
                try Task.checkCancellation()
                guard total > 0 else { throw SupervisorBackupStorageError.invalidArchive }
                guard fcntl(file, F_FULLFSYNC) == 0, fsync(output) == 0 else { throw Self.posixError() }
            } catch {
                var opened = stat()
                var current = stat()
                guard fstat(file, &opened) == 0,
                    fstatat(output, "archive.tar", &current, AT_SYMLINK_NOFOLLOW) == 0,
                    opened.st_dev == current.st_dev, opened.st_ino == current.st_ino,
                    unlinkat(output, "archive.tar", 0) == 0, fsync(output) == 0
                else {
                    throw SupervisorBackupStorageError.uncertainPublication
                }
                throw error
            }
        }
        try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    func assignUploadSlug(
        job: UUID, provisional: String, slug: String,
        location: SupervisorBackupLocation
    ) throws {
        try Self.checkSlug(provisional)
        try Self.checkSlug(slug)
        guard !uploadsInFlight.contains(job) else { throw SupervisorBackupStorageError.inUse }
        let workspace = try Self.openChild(Self.jobName(job), parent: workFD)
        defer { close(workspace) }
        guard try Self.readManifest(directory: workspace).matches(job: job, slug: provisional, location: location)
        else { throw SupervisorBackupStorageError.invalidManifest }
        let output = try Self.openChild("output", parent: workspace)
        defer { close(output) }
        let archive = try Self.openArchive("archive.tar", directory: output)
        close(archive)
        try Self.replaceManifest(Manifest(job: job, slug: slug, location: location), directory: workspace)
    }

    // The inspector checks the archive in an isolated guest; re-sealing here
    // prevents publishing a different file under the inspected metadata.
    func publishInspected(
        job: UUID, provisional: String, location: SupervisorBackupLocation,
        inspection: SupervisorBackupMetadataInspector.Result,
        maxArchiveBytes: UInt64
    ) async throws {
        try Self.checkSlug(provisional)
        try Self.checkSlug(inspection.metadata.slug)
        guard uploadsInFlight.insert(job).inserted else { throw SupervisorBackupStorageError.inUse }
        defer { uploadsInFlight.remove(job) }
        let workspace = try Self.openChild(Self.jobName(job), parent: workFD)
        defer { close(workspace) }
        guard try Self.readManifest(directory: workspace).matches(job: job, slug: provisional, location: location)
        else { throw SupervisorBackupStorageError.invalidManifest }
        let outputURL = workURL.appendingPathComponent(Self.jobName(job), isDirectory: true)
            .appendingPathComponent("output", isDirectory: true)
        let worker = Task.detached { try SupervisorRestorePipeline.seal(outputURL, maximumBytes: maxArchiveBytes) }
        let seal = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard seal == inspection.seal else { throw SupervisorRestorePipeline.Error.changedArchive }
        let existingLocations = await allKnownLocations()
        for otherLocation in existingLocations where otherLocation != location {
            do {
                let existing = try await metadata(slug: inspection.metadata.slug, location: otherLocation)
                guard try SupervisorBackupMetadata.compatible(existing.document, inspection.document) else {
                    throw SupervisorBackupStorageError.invalidArchive
                }
            } catch let error as POSIXError where error.code == .ENOENT {
                // This backup has not been published in the other location.
            }
        }
        let manifest = Manifest(
            job: job, slug: inspection.metadata.slug, location: location,
            metadata: inspection.document, archiveSize: Int64(seal.size))
        try Self.replaceManifest(manifest, directory: workspace)
        uploadsInFlight.remove(job)
        try await publish(job: job, slug: inspection.metadata.slug, location: location)
    }

    func discardWorkspaceIfPresent(job: UUID) async throws {
        var entry = stat()
        if fstatat(workFD, Self.jobName(job), &entry, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw Self.posixError()
        }
        guard entry.st_mode & S_IFMT == S_IFDIR else { throw SupervisorBackupStorageError.invalidManifest }
        try await discardWorkspace(job: job)
    }

    func discardWorkspace(job: UUID) async throws {
        guard !uploadsInFlight.contains(job) else { throw SupervisorBackupStorageError.inUse }
        let name = Self.jobName(job)
        let workspace = try Self.openChild(name, parent: workFD)
        defer { close(workspace) }
        let manifest = try Self.readManifest(directory: workspace)
        guard manifest.version == 1, manifest.job == job else { throw SupervisorBackupStorageError.invalidManifest }
        try Self.checkSlug(manifest.slug)
        let location = manifest.location ?? .local
        if case .mount(let mountName) = location {
            if let mountURL = try? await mountDirectoryURL(named: mountName) {
                let target = mountURL.appendingPathComponent("\(manifest.slug).tar")
                if FileManager.default.fileExists(atPath: target.path) {
                    throw SupervisorBackupStorageError.uncertainPublication
                }
            }
        } else {
            let destination = directory(for: location)
            var published = stat()
            if fstatat(destination, Self.archiveName(slug: manifest.slug, job: job), &published, AT_SYMLINK_NOFOLLOW)
                == 0
            {
                throw SupervisorBackupStorageError.uncertainPublication
            }
            guard errno == ENOENT else { throw Self.posixError() }
        }
        guard Set(try Self.names(in: workspace)) == Set(["manifest.plist", "output"]) else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        let output = try Self.openChild("output", parent: workspace)
        defer { close(output) }
        let names = try Self.names(in: output)
        guard names.isEmpty || names == ["archive.tar"] else { throw SupervisorBackupStorageError.invalidArchive }
        if !names.isEmpty {
            let file = openat(output, "archive.tar", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { throw Self.posixError() }
            defer { close(file) }
            var opened = stat()
            var current = stat()
            guard fstat(file, &opened) == 0,
                fstatat(output, "archive.tar", &current, AT_SYMLINK_NOFOLLOW) == 0
            else {
                throw Self.posixError()
            }
            guard opened.st_mode & S_IFMT == S_IFREG, opened.st_uid == getuid(),
                opened.st_mode & 0o077 == 0, opened.st_nlink == 1,
                opened.st_dev == current.st_dev, opened.st_ino == current.st_ino
            else {
                throw SupervisorBackupStorageError.invalidArchive
            }
            guard unlinkat(output, "archive.tar", 0) == 0, fsync(output) == 0 else { throw Self.posixError() }
        }
        guard unlinkat(workspace, "output", AT_REMOVEDIR) == 0,
            unlinkat(workspace, "manifest.plist", 0) == 0, fsync(workspace) == 0,
            unlinkat(workFD, name, AT_REMOVEDIR) == 0, fsync(workFD) == 0
        else {
            throw SupervisorBackupStorageError.uncertainDeletion
        }
    }

}
