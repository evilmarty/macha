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

    private struct Manifest: Codable, Equatable {
        let version: Int
        let job: UUID
        let slug: String
        let location: SupervisorBackupLocation?
        let metadata: Data?
        let archiveSize: Int64?

        init(job: UUID, slug: String, location: SupervisorBackupLocation,
             metadata: Data? = nil, archiveSize: Int64? = nil) {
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

    private struct OptionsRecord: Codable {
        let version: Int
        let daysUntilStale: Int
    }

    private static let optionsFilename = ".options.plist"
    static let defaultDaysUntilStale = 30

    private let rootFD: Int32
    private let workFD: Int32
    private let localFD: Int32
    private let cloudFD: Int32
    private let workURL: URL
    private var uploadsInFlight: Set<UUID> = []
    private var configuredDaysUntilStale: Int
    private var mounts: SupervisorMountsEndpoint?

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
                  fstat(local, &localInfo) == 0, fstat(cloud, &cloudInfo) == 0 else { throw Self.posixError() }
            guard rootInfo.st_dev == workInfo.st_dev, rootInfo.st_dev == localInfo.st_dev,
                  rootInfo.st_dev == cloudInfo.st_dev else {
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
              await mounts.backupMountURL(named: name) != nil else {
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
              info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0 else {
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
        guard try !Self.names(in: destination).contains(where: {
            location == .local ? Self.parsedSlug(from: $0) == slug : $0.hasPrefix("\(slug)-")
        }) else {
            throw POSIXError(.EEXIST)
        }
        guard fcntl(archive, F_FULLFSYNC) == 0 else { throw Self.posixError() }
        guard renameatx_np(output, "archive.tar", destination,
                           Self.archiveName(slug: slug, job: job), UInt32(RENAME_EXCL)) == 0 else {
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
              info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0 else {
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
    func stageUpload(job: UUID, slug: String, location: SupervisorBackupLocation,
                     upload: SupervisorUploadFile, maxArchiveBytes: UInt64) async throws {
        let reader = try upload.openForReading()
        defer {
            do { try reader.close() }
            catch { UnifiedLogging.supervisor.error("unable to close Supervisor upload reader") }
        }
        try await stage(job: job, slug: slug, location: location, reader: reader, maxArchiveBytes: maxArchiveBytes)
    }

    func stageStoredArchive(job: UUID, slug: String, location: SupervisorBackupLocation,
                            maxArchiveBytes: UInt64) async throws {
        let reader = try await open(slug: slug, location: location)
        defer {
            do { try reader.close() }
            catch { UnifiedLogging.supervisor.error("unable to close Supervisor backup reader") }
        }
        try await stage(job: job, slug: slug, location: location, reader: reader, maxArchiveBytes: maxArchiveBytes)
    }

    private func stage(job: UUID, slug: String, location: SupervisorBackupLocation,
                       reader: FileHandle, maxArchiveBytes: UInt64) async throws {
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
                            let count = Darwin.write(file, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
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
                      unlinkat(output, "archive.tar", 0) == 0, fsync(output) == 0 else {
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

    func assignUploadSlug(job: UUID, provisional: String, slug: String,
                          location: SupervisorBackupLocation) throws {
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
    func publishInspected(job: UUID, provisional: String, location: SupervisorBackupLocation,
                          inspection: SupervisorBackupMetadataInspector.Result,
                          maxArchiveBytes: UInt64) async throws {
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
        let manifest = Manifest(job: job, slug: inspection.metadata.slug, location: location,
                                metadata: inspection.document, archiveSize: Int64(seal.size))
        try Self.replaceManifest(manifest, directory: workspace)
        uploadsInFlight.remove(job)
        try await publish(job: job, slug: inspection.metadata.slug, location: location)
    }

    func copyBackup(
        slug: String, from source: SupervisorBackupLocation,
        to destinations: [SupervisorBackupLocation], maxArchiveBytes: UInt64
    ) async throws {
        try Self.checkSlug(slug)
        let sourceMeta = try await metadata(slug: slug, location: source)
        for destination in destinations where destination != source {
            if case .mount(let mountName) = destination {
                let mountURL = try await mountDirectoryURL(named: mountName)
                let reader = try await open(slug: slug, location: source)
                defer { try? reader.close() }
                try Self.publishStreamToMount(
                    sourceHandle: reader, slug: slug,
                    metadata: sourceMeta.document, mountURL: mountURL
                )
            } else {
                let jobID = UUID()
                _ = try createWorkspace(job: jobID, slug: slug, location: destination)
                do {
                    let reader = try await open(slug: slug, location: source)
                    defer { try? reader.close() }
                    try await stage(job: jobID, slug: slug, location: destination,
                                    reader: reader, maxArchiveBytes: maxArchiveBytes)
                    let workspace = try Self.openChild(Self.jobName(jobID), parent: workFD)
                    defer { close(workspace) }
                    let manifest = Manifest(
                        job: jobID, slug: slug, location: destination,
                        metadata: sourceMeta.document, archiveSize: sourceMeta.size
                    )
                    try Self.replaceManifest(manifest, directory: workspace)
                    try await publish(job: jobID, slug: slug, location: destination)
                } catch {
                    try? await discardWorkspaceIfPresent(job: jobID)
                    throw error
                }
            }
        }
    }

    func metadata(slug: String, location: SupervisorBackupLocation) async throws -> (document: Data, size: Int64) {
        if case .mount(let mountName) = location {
            try Self.checkSlug(slug)
            let mountURL = try await mountDirectoryURL(named: mountName)
            let archiveURL = mountURL.appendingPathComponent("\(slug).tar")
            let attrs = try Self.statRegularFile(at: archiveURL)
            let sidecarURL = mountURL.appendingPathComponent(Self.mountMetadataFilename(slug: slug))
            guard let document = try? Data(contentsOf: sidecarURL),
                  (try? JSONDecoder().decode(SupervisorBackupMetadata.self, from: document).slug) == slug else {
                throw SupervisorBackupStorageError.invalidManifest
            }
            return (document, attrs.st_size)
        }
        let directory = directory(for: location)
        let name = try archiveName(slug: slug, directory: directory)
        let jobText = String(name.dropLast(4).dropFirst(9))
        guard let job = UUID(uuidString: jobText) else { throw SupervisorBackupStorageError.invalidArchive }
        let archive = try Self.openArchive(name, directory: directory)
        defer { close(archive) }
        var info = stat()
        guard fstat(archive, &info) == 0 else { throw Self.posixError() }
        let workspace = try Self.openChild(Self.jobName(job), parent: workFD)
        defer { close(workspace) }
        let manifest = try Self.readManifest(directory: workspace)
        guard manifest.matches(job: job, slug: slug, location: location),
              let metadata = manifest.metadata, let size = manifest.archiveSize,
              size == info.st_size else { throw SupervisorBackupStorageError.invalidManifest }
        guard try JSONDecoder().decode(SupervisorBackupMetadata.self, from: metadata).slug == slug else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        return (metadata, size)
    }

    func metadataSnapshot(slug: String?) async throws -> [MetadataEntry] {
        var result: [MetadataEntry] = []
        for location in await allKnownLocations() {
            let ids: [String]
            do {
                ids = try await slugs(location: location)
            } catch {
                if case .mount = location { continue }
                throw error
            }
            for id in ids where slug == nil || slug == id {
                do {
                    let entry = try await metadata(slug: id, location: location)
                    result.append(MetadataEntry(location: location, document: entry.document, size: entry.size))
                } catch {
                    if case .mount = location { continue }
                    throw error
                }
            }
        }
        return result
    }

    // Discard only an unpublished job workspace after every writer has stopped.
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
            if fstatat(destination, Self.archiveName(slug: manifest.slug, job: job), &published, AT_SYMLINK_NOFOLLOW) == 0 {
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
                  fstatat(output, "archive.tar", &current, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw Self.posixError()
            }
            guard opened.st_mode & S_IFMT == S_IFREG, opened.st_uid == getuid(),
                  opened.st_mode & 0o077 == 0, opened.st_nlink == 1,
                  opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
                throw SupervisorBackupStorageError.invalidArchive
            }
            guard unlinkat(output, "archive.tar", 0) == 0, fsync(output) == 0 else { throw Self.posixError() }
        }
        guard unlinkat(workspace, "output", AT_REMOVEDIR) == 0,
              unlinkat(workspace, "manifest.plist", 0) == 0, fsync(workspace) == 0,
              unlinkat(workFD, name, AT_REMOVEDIR) == 0, fsync(workFD) == 0 else {
            throw SupervisorBackupStorageError.uncertainDeletion
        }
    }

    private static func replaceManifest(_ manifest: Manifest, directory: Int32) throws {
        let temporary = ".manifest-\(UUID().uuidString.lowercased()).tmp"
        let data = try PropertyListEncoder().encode(manifest)
        do {
            try Self.writeNew(data, name: temporary, directory: directory)
        } catch {
            let original = error
            if unlinkat(directory, temporary, 0) != 0 && errno != ENOENT {
                throw SupervisorBackupStorageError.uncertainPublication
            }
            guard fsync(directory) == 0 else { throw SupervisorBackupStorageError.uncertainPublication }
            throw original
        }
        guard renameat(directory, temporary, directory, "manifest.plist") == 0 else {
            let error = Self.posixError()
            if unlinkat(directory, temporary, 0) != 0 {
                throw SupervisorBackupStorageError.uncertainPublication
            }
            throw error
        }
        guard fsync(directory) == 0 else { throw SupervisorBackupStorageError.uncertainPublication }
    }

    func localSlugs() async throws -> [String] {
        try await slugs(location: .local)
    }

    // The caller must hold the lifecycle permit so no backup job or transfer
    // can race retention. Local backups are never subject to this policy.
    func expireCloudBackups(olderThan cutoff: Date) async throws {
        for slug in try await slugs(location: .cloud) {
            let name = try archiveName(slug: slug, directory: cloudFD)
            let fd = try Self.openArchive(name, directory: cloudFD)
            var info = stat()
            let result = fstat(fd, &info)
            let failure = result == 0 ? nil : Self.posixError()
            close(fd)
            if let failure { throw failure }
            let newest = max(
                Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000,
                Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
            )
            guard Date(timeIntervalSince1970: newest) < cutoff else { continue }
            _ = try await metadata(slug: slug, location: .cloud)
            try await delete(slug: slug, locations: [.cloud])
        }
    }

    func slugs(location: SupervisorBackupLocation) async throws -> [String] {
        if case .mount(let mountName) = location {
            let mountURL = try await mountDirectoryURL(named: mountName)
            let items = try FileManager.default.contentsOfDirectory(atPath: mountURL.path)
            var result: Set<String> = []
            for item in items where item.hasSuffix(".tar") && !item.hasPrefix(".") {
                let candidate = String(item.dropLast(4))
                guard candidate.utf8.count == 8,
                      candidate.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    continue
                }
                result.insert(candidate)
            }
            return result.sorted()
        }
        let fd = directory(for: location)
        var result: Set<String> = []
        for name in try Self.names(in: fd) {
            let slug: String
            if location == .local {
                guard let parsed = Self.parsedSlug(from: name) else { continue }
                slug = parsed
            } else {
                slug = try Self.slug(from: name)
            }
            guard result.insert(slug).inserted else { throw SupervisorBackupStorageError.invalidArchive }
            let archive = try Self.openArchive(name, directory: fd)
            close(archive)
        }
        return result.sorted()
    }

    // The returned handle remains readable if the archive is subsequently deleted.
    func openLocal(slug: String) async throws -> FileHandle {
        try await open(slug: slug, location: .local)
    }

    func openFirstAvailable(slug: String) async throws -> FileHandle {
        for location in await allKnownLocations() {
            do {
                return try await open(slug: slug, location: location)
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            }
        }
        throw POSIXError(.ENOENT)
    }

    func open(slug: String, location: SupervisorBackupLocation) async throws -> FileHandle {
        if case .mount(let mountName) = location {
            try Self.checkSlug(slug)
            let mountURL = try await mountDirectoryURL(named: mountName)
            let target = mountURL.appendingPathComponent("\(slug).tar")
            let fd = Darwin.open(target.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Self.posixError() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
                close(fd)
                throw SupervisorBackupStorageError.invalidArchive
            }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let fd = directory(for: location)
        let name = try archiveName(slug: slug, directory: fd)
        return FileHandle(fileDescriptor: try Self.openArchive(name, directory: fd), closeOnDealloc: true)
    }

    // The caller must serialize deletion with publication and job recovery.
    func deleteLocal(slug: String) async throws {
        try await delete(slug: slug, location: .local)
    }

    func delete(slug: String, location: SupervisorBackupLocation) async throws {
        if case .mount(let mountName) = location {
            try Self.checkSlug(slug)
            let mountURL = try await mountDirectoryURL(named: mountName)
            let target = mountURL.appendingPathComponent("\(slug).tar")
            guard unlink(target.path) == 0 else { throw Self.posixError() }
            let sidecar = mountURL.appendingPathComponent(Self.mountMetadataFilename(slug: slug))
            _ = unlink(sidecar.path)
            return
        }
        let directory = directory(for: location)
        let name = try archiveName(slug: slug, directory: directory)
        let fd = try Self.openArchive(name, directory: directory)
        defer { close(fd) }
        var opened = stat()
        var current = stat()
        guard fstat(fd, &opened) == 0,
              fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw Self.posixError()
        }
        guard opened.st_dev == current.st_dev, opened.st_ino == current.st_ino,
              current.st_mode & S_IFMT == S_IFREG, current.st_nlink == 1 else {
            throw SupervisorBackupStorageError.invalidArchive
        }
        guard unlinkat(directory, name, 0) == 0 else { throw Self.posixError() }
        guard fsync(directory) == 0 else { throw SupervisorBackupStorageError.uncertainDeletion }
    }

    // The caller must hold the shared job slot for the entire operation.
    func delete(slug: String, locations: Set<SupervisorBackupLocation>?) async throws {
        try Self.checkSlug(slug)
        let known = await allKnownLocations()
        let selected = locations ?? Set(known)
        guard !selected.isEmpty else { throw SupervisorBackupStorageError.invalidName }
        var existing: [(SupervisorBackupLocation, UUID?)] = []
        for location in known where selected.contains(location) {
            if case .mount(let mountName) = location {
                guard let mountURL = try? await mountDirectoryURL(named: mountName) else { continue }
                let target = mountURL.appendingPathComponent("\(slug).tar")
                if FileManager.default.fileExists(atPath: target.path) {
                    existing.append((location, nil))
                }
                continue
            }
            let directory = directory(for: location)
            let name: String
            do {
                name = try archiveName(slug: slug, directory: directory)
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            }
            let fd = try Self.openArchive(name, directory: directory)
            close(fd)
            let jobText = String(name.dropLast(4).dropFirst(9))
            guard let job = UUID(uuidString: jobText) else { throw SupervisorBackupStorageError.invalidArchive }
            existing.append((location, job))
        }
        guard !existing.isEmpty else { throw POSIXError(.ENOENT) }
        var deleted = false
        do {
            for (location, job) in existing {
                try await delete(slug: slug, location: location)
                deleted = true
                if let job {
                    try await discardWorkspace(job: job)
                }
            }
        } catch {
            if deleted { throw SupervisorBackupStorageError.uncertainDeletion }
            throw error
        }
    }

    private func allKnownLocations() async -> [SupervisorBackupLocation] {
        let activeMounts = (await mounts?.activeBackupMounts() ?? []).map { SupervisorBackupLocation.mount($0.name) }
        return [.local] + activeMounts + [.cloud]
    }

    private func mountDirectoryURL(named name: String) async throws -> URL {
        guard let mounts, let url = await mounts.backupMountURL(named: name) else {
            throw POSIXError(.ENOENT)
        }
        return url
    }

    private static func mountMetadataFilename(slug: String) -> String {
        ".macha-meta-\(slug).json"
    }

    private static func statRegularFile(at url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw SupervisorBackupStorageError.invalidArchive
        }
        return info
    }

    private static func publishStreamToMount(
        sourceHandle: FileHandle, slug: String, metadata: Data?, mountURL: URL
    ) throws {
        let finalURL = mountURL.appendingPathComponent("\(slug).tar")
        if FileManager.default.fileExists(atPath: finalURL.path) {
            throw POSIXError(.EEXIST)
        }
        let tempName = ".staging-\(UUID().uuidString.lowercased()).tar"
        let tempURL = mountURL.appendingPathComponent(tempName)
        let destFD = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard destFD >= 0 else { throw posixError() }
        do {
            while let chunk = try sourceHandle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try chunk.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        let written = Darwin.write(destFD, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                        if written < 0 && errno == EINTR { continue }
                        guard written > 0 else { throw written == 0 ? POSIXError(.EIO) : posixError() }
                        offset += written
                    }
                }
            }
            _ = fsync(destFD)
            close(destFD)
        } catch {
            close(destFD)
            _ = unlink(tempURL.path)
            throw error
        }
        guard rename(tempURL.path, finalURL.path) == 0 else {
            let error = posixError()
            _ = unlink(tempURL.path)
            throw error
        }
        if let metadata {
            let metaTemp = mountURL.appendingPathComponent(".meta-\(UUID().uuidString.lowercased()).tmp")
            let metaFinal = mountURL.appendingPathComponent(mountMetadataFilename(slug: slug))
            try metadata.write(to: metaTemp, options: .atomic)
            _ = rename(metaTemp.path, metaFinal.path)
        }
    }

    private func directory(for location: SupervisorBackupLocation) -> Int32 {
        switch location {
        case .local: localFD
        case .cloud: cloudFD
        case .mount: preconditionFailure("Mount locations use URL-based cross-filesystem I/O")
        }
    }

    private func archiveName(slug: String, directory: Int32) throws -> String {
        try Self.checkSlug(slug)
        let matches = try Self.names(in: directory).filter {
            directory == localFD ? Self.parsedSlug(from: $0) == slug : $0.hasPrefix("\(slug)-")
        }
        guard matches.count <= 1 else { throw SupervisorBackupStorageError.invalidArchive }
        guard let name = matches.first else { throw POSIXError(.ENOENT) }
        guard try Self.slug(from: name) == slug else { throw SupervisorBackupStorageError.invalidArchive }
        return name
    }

    private static func slug(from name: String) throws -> String {
        guard let slug = parsedSlug(from: name) else { throw SupervisorBackupStorageError.invalidArchive }
        return slug
    }

    private static func parsedSlug(from name: String) -> String? {
        guard name.utf8.count == 49, name.hasSuffix(".tar") else {
            return nil
        }
        let parts = name.dropLast(4).split(separator: "-", maxSplits: 1)
        guard parts.count == 2, let job = UUID(uuidString: String(parts[1])),
              name == archiveName(slug: String(parts[0]), job: job) else {
            return nil
        }
        let slug = String(parts[0])
        guard slug.utf8.count == 8,
              slug.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return slug
    }

    private static func openArchive(_ name: String, directory: Int32) throws -> Int32 {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw posixError() }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0 else {
                throw SupervisorBackupStorageError.invalidArchive
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func checkSlug(_ slug: String) throws {
        guard slug.utf8.count == 8,
              slug.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw SupervisorBackupStorageError.invalidName
        }
    }

    private static func jobName(_ job: UUID) -> String {
        job.uuidString.lowercased()
    }

    private static func archiveName(slug: String, job: UUID) -> String {
        "\(slug)-\(jobName(job)).tar"
    }

    private static func names(in directory: Int32) throws -> [String] {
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

    private static func openDirectory(_ path: String) throws -> Int32 {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        return fd
    }

    private static func openChild(_ name: String, parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        do {
            try checkDirectory(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func childDirectory(_ name: String, parent: Int32) throws -> Int32 {
        if mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw posixError() }
        return try openChild(name, parent: parent)
    }

    private static func checkDirectory(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 else { throw SupervisorBackupStorageError.invalidDirectory }
    }

    private static func writeNew(_ data: Data, name: String, directory: Int32) throws {
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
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
    }

    private static func readManifest(directory: Int32) throws -> Manifest {
        let fd = openat(directory, "manifest.plist", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 1_048_576 else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 1_048_576 else { throw SupervisorBackupStorageError.invalidManifest }
        }
        return try PropertyListDecoder().decode(Manifest.self, from: data)
    }

    private static func readOptionsIfPresent(directory: Int32) throws -> OptionsRecord? {
        let fd = openat(directory, optionsFilename, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 64 * 1024 else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 64 * 1024 else { throw SupervisorBackupStorageError.invalidManifest }
        }
        let record = try PropertyListDecoder().decode(OptionsRecord.self, from: data)
        guard record.version == 1, record.daysUntilStale >= 1 else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        return record
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
