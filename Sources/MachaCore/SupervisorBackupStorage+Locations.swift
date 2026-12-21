import Darwin
import Foundation

extension SupervisorBackupStorage {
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
                    try await stage(
                        job: jobID, slug: slug, location: destination,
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
                (try? JSONDecoder().decode(SupervisorBackupMetadata.self, from: document).slug) == slug
            else {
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
            size == info.st_size
        else { throw SupervisorBackupStorageError.invalidManifest }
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
                    candidate.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else {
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
            fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0
        else {
            throw Self.posixError()
        }
        guard opened.st_dev == current.st_dev, opened.st_ino == current.st_ino,
            current.st_mode & S_IFMT == S_IFREG, current.st_nlink == 1
        else {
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

    func allKnownLocations() async -> [SupervisorBackupLocation] {
        let activeMounts = (await mounts?.activeBackupMounts() ?? []).map { SupervisorBackupLocation.mount($0.name) }
        return [.local] + activeMounts + [.cloud]
    }

    func mountDirectoryURL(named name: String) async throws -> URL {
        guard let mounts, let url = await mounts.backupMountURL(named: name) else {
            throw POSIXError(.ENOENT)
        }
        return url
    }

    static func mountMetadataFilename(slug: String) -> String {
        ".macha-meta-\(slug).json"
    }

    static func statRegularFile(at url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw SupervisorBackupStorageError.invalidArchive
        }
        return info
    }

    static func publishStreamToMount(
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
                        let written = Darwin.write(
                            destFD, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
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

}
