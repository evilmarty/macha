import CBackupArchive
import Darwin
import Foundation

enum BackupArchiveRestorer {
    enum Error: LocalizedError {
        case invalidDirectory
        case invalidArchive(String)
        case timedOut

        var errorDescription: String? {
            switch self {
            case .invalidDirectory: "The restore directories are not private or are invalid."
            case .invalidArchive(let reason): "Invalid restore archive: \(reason)"
            case .timedOut: "Backup restoration timed out."
            }
        }
    }

    static func restoreWithTimeout(
        workspace: URL, seal: SupervisorRestorePipeline.Seal,
        candidate: URL, sslSource: URL,
        password: String?, restoreDatabase: Bool, restoreSSL: Bool,
        maxEntries: Int, maxBytes: Int64
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try restore(
                    workspace: workspace, seal: seal, candidate: candidate, sslSource: sslSource,
                    password: password, restoreDatabase: restoreDatabase, restoreSSL: restoreSSL,
                    maxEntries: maxEntries, maxBytes: maxBytes
                )
            }
            group.addTask {
                try await Task.sleep(for: .seconds(600))
                throw Error.timedOut
            }
            defer { group.cancelAll() }
            guard try await group.next() != nil else { throw Error.invalidArchive("restore did not finish") }
        }
    }

    static func restore(
        workspace: URL, seal: SupervisorRestorePipeline.Seal,
        candidate: URL, sslSource: URL,
        password: String?, restoreDatabase: Bool, restoreSSL: Bool,
        maxEntries: Int, maxBytes: Int64
    ) throws {
        guard maxEntries > 0, maxBytes >= 0 else { throw SupervisorRestorePipeline.Error.invalidLimits }
        let parent = candidate.deletingLastPathComponent()
        let workspaceFD = try openPrivateDirectory(workspace)
        defer { close(workspaceFD) }
        let parentFD = try openPrivateDirectory(parent)
        defer { close(parentFD) }
        guard candidate.lastPathComponent == "candidate",
              try names(parentFD) == ["candidate"] else {
            throw Error.invalidDirectory
        }
        let candidateFD = try openPrivateChild("candidate", parent: parentFD)
        defer { close(candidateFD) }
        guard Set(try names(candidateFD)) == Set(["homeassistant", "ssl"]) else {
            throw Error.invalidDirectory
        }
        let homeassistantFD = try openPrivateChild("homeassistant", parent: candidateFD)
        defer { close(homeassistantFD) }
        let targetSSLFD = try openPrivateChild("ssl", parent: candidateFD)
        defer { close(targetSSLFD) }
        guard try names(targetSSLFD).isEmpty else { throw Error.invalidDirectory }
        let sslSourceFD = try openPrivateDirectory(sslSource)
        defer { close(sslSourceFD) }

        let workspacePath = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        let parentPath = parent.resolvingSymlinksInPath().standardizedFileURL.path
        let sslSourcePath = sslSource.resolvingSymlinksInPath().standardizedFileURL.path
        guard disjoint(workspacePath, parentPath),
              disjoint(workspacePath, sslSourcePath),
              disjoint(parentPath, sslSourcePath) else {
            throw Error.invalidDirectory
        }
        for reserved in [".HA_RESTORE", ".HA_RESTORE_RESULT"] {
            guard try !entryExists(reserved, parent: candidateFD),
                  try !entryExists(reserved, parent: homeassistantFD) else {
                throw Error.invalidDirectory
            }
        }

        let document = try BackupMetadataReader.read(workspace: workspace, seal: seal)
        let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document)
        guard metadata.protected == (password != nil) else {
            throw Error.invalidArchive("incorrect password state")
        }
        guard !restoreSSL || metadata.folders.contains(SupervisorBackupFolder.ssl.rawValue) else {
            throw SupervisorRestorePipeline.Error.sslNotInBackup
        }
        let (entryAllowance, overflow1) = Int64(maxEntries).multipliedReportingOverflow(by: 10_240)
        let (sum, overflow2) = maxBytes.addingReportingOverflow(entryAllowance)
        let (expandedLimit, overflow3) = sum.addingReportingOverflow(10_485_760)
        guard !overflow1, !overflow2, !overflow3 else {
            throw SupervisorRestorePipeline.Error.invalidLimits
        }

        let fd = openat(workspaceFD, "archive.tar", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == seal.device, info.st_ino == seal.inode,
              info.st_size == seal.size, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1 else {
            throw SupervisorRestorePipeline.Error.changedArchive
        }
        guard let outer = archive_read_new() else { throw Error.invalidArchive("cannot open archive") }
        defer { _ = archive_read_free(outer) }
        guard archive_read_support_format_tar(outer) == 0,
              archive_read_open_fd(outer, fd, 65_536) == 0 else {
            throw Error.invalidArchive("cannot open archive")
        }

        let suffix = metadata.compressed ? ".tar.gz" : ".tar"
        let hasPreservedBackups = try entryExists("backups", parent: homeassistantFD)
        var namesSeen = Set<String>()
        var count = 0
        var total: Int64 = 0
        var restoredHomeAssistant = false
        var restoredSSL = false

        while true {
            try Task.checkCancellation()
            var entry: OpaquePointer?
            let status = archive_read_next_header(outer, &entry)
            if status == 1 { break }
            guard status == 0, let entry, let path = archive_entry_pathname(entry),
                  let raw = String(validatingCString: path) else {
                throw Error.invalidArchive("invalid outer entry")
            }
            let name = try canonical(raw)
            let size = archive_entry_size(entry)
            guard namesSeen.count < 2 + SupervisorBackupFolder.allCases.count + metadata.addons.count,
                  namesSeen.insert(name).inserted,
                  archive_entry_filetype(entry) == S_IFREG,
                  archive_entry_hardlink(entry) == nil, size > 0 else {
                throw Error.invalidArchive("invalid outer entry")
            }
            let isHomeAssistant = name == "homeassistant" + suffix
            let isSSL = name == "ssl" + suffix
            if isHomeAssistant || (restoreSSL && isSSL) {
                let source = RestorerOuterSource(archive: outer, remaining: size)
                let plaintext: () throws -> Data?
                if let password {
                    let decryptor = try SecureTarReader(size: size, password: password, read: source.read)
                    var checkedHeader = false
                    plaintext = {
                        guard let data = try decryptor.next() else { return nil }
                        if decryptor.isLegacy && !checkedHeader {
                            let gzip = data.starts(with: [0x1f, 0x8b, 0x08])
                            let tar = data.count >= 262 && data[257..<262].elementsEqual("ustar".utf8)
                            guard gzip || tar else { throw SecureTarReader.Error.invalidEncryption }
                            checkedHeader = true
                        }
                        return data
                    }
                } else {
                    plaintext = { try source.next() }
                }
                let expanded: () throws -> Data?
                if metadata.compressed {
                    let gzip = try BackupGzipReader(limit: expandedLimit, source: plaintext)
                    expanded = { try gzip.next() }
                } else {
                    let limited = RestorerLimitedStream(limit: expandedLimit, source: plaintext)
                    expanded = { try limited.next() }
                }
                let extracted = try extractInner(
                    source: expanded,
                    destination: isHomeAssistant ? homeassistantFD : targetSSLFD,
                    component: isHomeAssistant ? "homeassistant" : "ssl",
                    skipDatabase: isHomeAssistant && !restoreDatabase,
                    preserveBackups: isHomeAssistant && hasPreservedBackups,
                    maxEntries: maxEntries - count,
                    maxBytes: maxBytes - total
                )
                count += extracted.count
                total += extracted.size
                guard source.remaining == 0 else { throw Error.invalidArchive("incomplete archive member") }
                if isHomeAssistant { restoredHomeAssistant = true }
                if isSSL { restoredSSL = true }
            }
            guard archive_read_data_skip(outer) == 0 else {
                throw Error.invalidArchive("unreadable outer entry")
            }
        }

        guard restoredHomeAssistant else { throw Error.invalidArchive("missing Home Assistant archive") }
        if restoreSSL {
            guard restoredSSL else { throw SupervisorRestorePipeline.Error.sslNotInBackup }
        } else {
            try copyDirectoryTree(from: sslSourceFD, to: targetSSLFD, depth: 0)
        }
        guard fsync(homeassistantFD) == 0, fsync(targetSSLFD) == 0, fsync(candidateFD) == 0 else {
            throw posixError()
        }
    }

    static func restoreFoldersWithTimeout(
        workspace: URL, seal: SupervisorRestorePipeline.Seal,
        directory: URL, folders: Set<SupervisorBackupFolder>,
        password: String?, maxEntries: Int, maxBytes: Int64
    ) async throws {
        guard !folders.isEmpty else { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try restoreFolders(
                    workspace: workspace, seal: seal, directory: directory, folders: folders,
                    password: password, maxEntries: maxEntries, maxBytes: maxBytes
                )
            }
            group.addTask {
                try await Task.sleep(for: .seconds(600))
                throw Error.timedOut
            }
            defer { group.cancelAll() }
            guard try await group.next() != nil else { throw Error.invalidArchive("restore did not finish") }
        }
    }

    static func restoreFolders(
        workspace: URL, seal: SupervisorRestorePipeline.Seal,
        directory: URL, folders: Set<SupervisorBackupFolder>,
        password: String?, maxEntries: Int, maxBytes: Int64
    ) throws {
        guard !folders.isEmpty else { return }
        guard maxEntries > 0, maxBytes >= 0 else { throw SupervisorRestorePipeline.Error.invalidLimits }
        let workspaceFD = try openPrivateDirectory(workspace)
        defer { close(workspaceFD) }
        let rootFD = try openPrivateDirectory(directory)
        defer { close(rootFD) }
        let workspacePath = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        guard disjoint(workspacePath, rootPath) else { throw Error.invalidDirectory }

        let document = try BackupMetadataReader.read(workspace: workspace, seal: seal)
        let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document)
        guard metadata.protected == (password != nil) else {
            throw Error.invalidArchive("incorrect password state")
        }
        for folder in folders {
            guard metadata.folders.contains(folder.rawValue) else {
                if folder == .ssl { throw SupervisorRestorePipeline.Error.sslNotInBackup }
                throw SupervisorRestorePipeline.Error.folderNotInBackup(folder.rawValue)
            }
        }
        let (entryAllowance, overflow1) = Int64(maxEntries).multipliedReportingOverflow(by: 10_240)
        let (sum, overflow2) = maxBytes.addingReportingOverflow(entryAllowance)
        let (expandedLimit, overflow3) = sum.addingReportingOverflow(10_485_760)
        guard !overflow1, !overflow2, !overflow3 else {
            throw SupervisorRestorePipeline.Error.invalidLimits
        }

        let fd = openat(workspaceFD, "archive.tar", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == seal.device, info.st_ino == seal.inode,
              info.st_size == seal.size, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1 else {
            throw SupervisorRestorePipeline.Error.changedArchive
        }
        guard let outer = archive_read_new() else { throw Error.invalidArchive("cannot open archive") }
        defer { _ = archive_read_free(outer) }
        guard archive_read_support_format_tar(outer) == 0,
              archive_read_open_fd(outer, fd, 65_536) == 0 else {
            throw Error.invalidArchive("cannot open archive")
        }

        let suffix = metadata.compressed ? ".tar.gz" : ".tar"
        let requestedMembers: [String: SupervisorBackupFolder] = Dictionary(
            uniqueKeysWithValues: folders.map { ($0.archiveStem + suffix, $0) }
        )
        var namesSeen = Set<String>()
        var restoredFolders = Set<SupervisorBackupFolder>()
        var stagedSwaps: [(folder: SupervisorBackupFolder, target: URL, staged: URL)] = []
        var count = 0
        var total: Int64 = 0

        do {
            while true {
                try Task.checkCancellation()
                var entry: OpaquePointer?
                let status = archive_read_next_header(outer, &entry)
                if status == 1 { break }
                guard status == 0, let entry, let path = archive_entry_pathname(entry),
                      let raw = String(validatingCString: path) else {
                    throw Error.invalidArchive("invalid outer entry")
                }
                let name = try canonical(raw)
                let size = archive_entry_size(entry)
                guard namesSeen.count < 2 + SupervisorBackupFolder.allCases.count + metadata.addons.count,
                      namesSeen.insert(name).inserted,
                      archive_entry_filetype(entry) == S_IFREG,
                      archive_entry_hardlink(entry) == nil, size > 0 else {
                    throw Error.invalidArchive("invalid outer entry")
                }
                if let folder = requestedMembers[name] {
                    let targetURL = try folder.ensureDirectory(in: directory)
                    let parentURL = targetURL.deletingLastPathComponent()
                    let stagingName = ".restore-\(folder.archiveStem)-\(UUID().uuidString.lowercased())"
                    let stagingURL = parentURL.appendingPathComponent(stagingName, isDirectory: true)
                    let parentFD = try openPrivateDirectory(parentURL)
                    defer { close(parentFD) }
                    guard mkdirat(parentFD, stagingName, 0o700) == 0 else { throw posixError() }
                    stagedSwaps.append((folder, targetURL, stagingURL))
                    let stagingFD = try openPrivateChild(stagingName, parent: parentFD)
                    defer { close(stagingFD) }

                    let source = RestorerOuterSource(archive: outer, remaining: size)
                    let plaintext: () throws -> Data?
                    if let password {
                        let decryptor = try SecureTarReader(size: size, password: password, read: source.read)
                        var checkedHeader = false
                        plaintext = {
                            guard let data = try decryptor.next() else { return nil }
                            if decryptor.isLegacy && !checkedHeader {
                                let gzip = data.starts(with: [0x1f, 0x8b, 0x08])
                                let tar = data.count >= 262 && data[257..<262].elementsEqual("ustar".utf8)
                                guard gzip || tar else { throw SecureTarReader.Error.invalidEncryption }
                                checkedHeader = true
                            }
                            return data
                        }
                    } else {
                        plaintext = { try source.next() }
                    }
                    let expanded: () throws -> Data?
                    if metadata.compressed {
                        let gzip = try BackupGzipReader(limit: expandedLimit, source: plaintext)
                        expanded = { try gzip.next() }
                    } else {
                        let limited = RestorerLimitedStream(limit: expandedLimit, source: plaintext)
                        expanded = { try limited.next() }
                    }
                    let extracted = try extractInner(
                        source: expanded,
                        destination: stagingFD,
                        component: folder.archiveStem,
                        skipDatabase: false,
                        preserveBackups: false,
                        maxEntries: maxEntries - count,
                        maxBytes: maxBytes - total
                    )
                    count += extracted.count
                    total += extracted.size
                    guard source.remaining == 0 else { throw Error.invalidArchive("incomplete archive member") }
                    guard fsync(stagingFD) == 0, fsync(parentFD) == 0 else { throw posixError() }
                    restoredFolders.insert(folder)
                }
                guard archive_read_data_skip(outer) == 0 else {
                    throw Error.invalidArchive("unreadable outer entry")
                }
            }
            guard restoredFolders == folders else {
                throw Error.invalidArchive("missing requested folder archive")
            }
            for (_, targetURL, stagingURL) in stagedSwaps {
                guard renamex_np(stagingURL.path, targetURL.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw posixError()
                }
                let parentFD = try openPrivateDirectory(targetURL.deletingLastPathComponent())
                defer { close(parentFD) }
                guard fsync(parentFD) == 0 else { throw posixError() }
                try? FileManager.default.removeItem(at: stagingURL)
            }
        } catch {
            for (_, _, stagingURL) in stagedSwaps {
                try? FileManager.default.removeItem(at: stagingURL)
            }
            throw error
        }
    }

    static func restoreAddonsWithTimeout(
        workspace: URL, seal: SupervisorRestorePipeline.Seal,
        directory: URL, addons: Set<String>,
        registry: SupervisorAppRegistry?,
        password: String?, maxEntries: Int, maxBytes: Int64
    ) async throws {
        guard !addons.isEmpty else { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await restoreAddons(
                    workspace: workspace, seal: seal, directory: directory, addons: addons,
                    registry: registry, password: password, maxEntries: maxEntries, maxBytes: maxBytes
                )
            }
            group.addTask {
                try await Task.sleep(for: .seconds(600))
                throw Error.timedOut
            }
            defer { group.cancelAll() }
            guard try await group.next() != nil else { throw Error.invalidArchive("restore did not finish") }
        }
    }

    static func restoreAddons(
        workspace: URL, seal: SupervisorRestorePipeline.Seal,
        directory: URL, addons: Set<String>,
        registry: SupervisorAppRegistry?,
        password: String?, maxEntries: Int, maxBytes: Int64
    ) async throws {
        guard !addons.isEmpty else { return }
        guard maxEntries > 0, maxBytes >= 0 else { throw SupervisorRestorePipeline.Error.invalidLimits }
        let workspaceFD = try openPrivateDirectory(workspace)
        defer { close(workspaceFD) }
        let rootFD = try openPrivateDirectory(directory)
        defer { close(rootFD) }
        let workspacePath = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        guard disjoint(workspacePath, rootPath) else { throw Error.invalidDirectory }

        let document = try BackupMetadataReader.read(workspace: workspace, seal: seal)
        let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document)
        guard metadata.protected == (password != nil) else {
            throw Error.invalidArchive("incorrect password state")
        }
        let availableSlugs = Set(metadata.addons.map(\.slug))
        for slug in addons {
            guard availableSlugs.contains(slug) else {
                throw SupervisorRestorePipeline.Error.addonNotInBackup(slug)
            }
        }
        let (entryAllowance, overflow1) = Int64(maxEntries).multipliedReportingOverflow(by: 10_240)
        let (sum, overflow2) = maxBytes.addingReportingOverflow(entryAllowance)
        let (expandedLimit, overflow3) = sum.addingReportingOverflow(10_485_760)
        guard !overflow1, !overflow2, !overflow3 else {
            throw SupervisorRestorePipeline.Error.invalidLimits
        }

        let stagingRoot = workspace.appendingPathComponent("addons-restore-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: stagingRoot) }
        let stagingRootFD = try openPrivateDirectory(stagingRoot)
        defer { close(stagingRootFD) }

        let extractedApps: [(slug: String, directory: URL)] = try {
            let fd = openat(workspaceFD, "archive.tar", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw posixError() }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == seal.device, info.st_ino == seal.inode,
                  info.st_size == seal.size, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1 else {
                throw SupervisorRestorePipeline.Error.changedArchive
            }
            guard let outer = archive_read_new() else { throw Error.invalidArchive("cannot open archive") }
            defer { _ = archive_read_free(outer) }
            guard archive_read_support_format_tar(outer) == 0,
                  archive_read_open_fd(outer, fd, 65_536) == 0 else {
                throw Error.invalidArchive("cannot open archive")
            }

            let suffix = metadata.compressed ? ".tar.gz" : ".tar"
            let requestedMembers: [String: String] = Dictionary(
                uniqueKeysWithValues: addons.map { ($0 + suffix, $0) }
            )
            let maxOuterEntries = 2 + SupervisorBackupFolder.allCases.count + metadata.addons.count
            var namesSeen = Set<String>()
            var extracted: [(slug: String, directory: URL)] = []
            var count = 0
            var total: Int64 = 0

            while true {
                try Task.checkCancellation()
                var entry: OpaquePointer?
                let status = archive_read_next_header(outer, &entry)
                if status == 1 { break }
                guard status == 0, let entry, let path = archive_entry_pathname(entry),
                      let raw = String(validatingCString: path) else {
                    throw Error.invalidArchive("invalid outer entry")
                }
                let name = try canonical(raw)
                let size = archive_entry_size(entry)
                guard namesSeen.count < maxOuterEntries,
                      namesSeen.insert(name).inserted,
                      archive_entry_filetype(entry) == S_IFREG,
                      archive_entry_hardlink(entry) == nil, size > 0 else {
                    throw Error.invalidArchive("invalid outer entry")
                }
                if let slug = requestedMembers[name] {
                    guard mkdirat(stagingRootFD, slug, 0o700) == 0 else { throw posixError() }
                    let appStagingFD = try openPrivateChild(slug, parent: stagingRootFD)
                    defer { close(appStagingFD) }

                    let source = RestorerOuterSource(archive: outer, remaining: size)
                    let plaintext: () throws -> Data?
                    if let password {
                        let decryptor = try SecureTarReader(size: size, password: password, read: source.read)
                        var checkedHeader = false
                        plaintext = {
                            guard let data = try decryptor.next() else { return nil }
                            if decryptor.isLegacy && !checkedHeader {
                                let gzip = data.starts(with: [0x1f, 0x8b, 0x08])
                                let tar = data.count >= 262 && data[257..<262].elementsEqual("ustar".utf8)
                                guard gzip || tar else { throw SecureTarReader.Error.invalidEncryption }
                                checkedHeader = true
                            }
                            return data
                        }
                    } else {
                        plaintext = { try source.next() }
                    }
                    let expanded: () throws -> Data?
                    if metadata.compressed {
                        let gzip = try BackupGzipReader(limit: expandedLimit, source: plaintext)
                        expanded = { try gzip.next() }
                    } else {
                        let limited = RestorerLimitedStream(limit: expandedLimit, source: plaintext)
                        expanded = { try limited.next() }
                    }
                    let result = try extractInner(
                        source: expanded,
                        destination: appStagingFD,
                        component: slug,
                        skipDatabase: false,
                        preserveBackups: false,
                        maxEntries: maxEntries - count,
                        maxBytes: maxBytes - total
                    )
                    count += result.count
                    total += result.size
                    guard source.remaining == 0 else { throw Error.invalidArchive("incomplete archive member") }
                    extracted.append((slug, stagingRoot.appendingPathComponent(slug, isDirectory: true)))
                }
                guard archive_read_data_skip(outer) == 0 else {
                    throw Error.invalidArchive("unreadable outer entry")
                }
            }
            guard Set(extracted.map(\.slug)) == addons else {
                throw Error.invalidArchive("missing requested addon archive")
            }
            return extracted
        }()

        let appsDirectory = directory.appendingPathComponent("apps", isDirectory: true)
        let appConfigsDirectory = directory.appendingPathComponent("app_configs", isDirectory: true)
        for (slug, extractedDir) in extractedApps {
            try await SupervisorAppBackup.applyRestoredApp(
                slug: slug,
                extractedDirectory: extractedDir,
                appsDirectory: appsDirectory,
                appConfigsDirectory: appConfigsDirectory,
                registry: registry
            )
        }
    }

    private struct ExtractedResult {
        let size: Int64
        let count: Int
    }

    private struct DirectoryMetadata {
        let components: [String]
        let mode: mode_t
        let mtime: timespec?
    }

    private static let databaseFiles: Set<String> = [
        "home-assistant_v2.db",
        "home-assistant_v2.db-wal",
        "home-assistant_v2.db-shm",
        "home-assistant_v2.db-journal"
    ]

    private static func extractInner(
        source: @escaping () throws -> Data?,
        destination: Int32,
        component: String,
        skipDatabase: Bool,
        preserveBackups: Bool,
        maxEntries: Int,
        maxBytes: Int64
    ) throws -> ExtractedResult {
        let stream = RestorerArchiveStream(source: source)
        guard let archive = archive_read_new() else {
            throw Error.invalidArchive("cannot open inner archive")
        }
        defer {
            _ = archive_read_free(archive)
            withExtendedLifetime(stream) {}
        }
        guard archive_read_support_format_tar(archive) == 0,
              archive_read_open(archive, Unmanaged.passUnretained(stream).toOpaque(), nil, restorerArchiveRead, nil) == 0 else {
            throw stream.error ?? Error.invalidArchive("cannot open inner archive")
        }

        var entries: [String: String] = [:]
        var total: Int64 = 0
        var rootSeen = false
        var directories: [DirectoryMetadata] = []

        while true {
            try Task.checkCancellation()
            var entry: OpaquePointer?
            stream.headerBytes = 0
            stream.readingHeader = true
            let status = archive_read_next_header(archive, &entry)
            stream.readingHeader = false
            if status == 1 { break }
            guard status == 0, let entry, let path = archive_entry_pathname(entry),
                  let raw = String(validatingCString: path) else {
                throw stream.error ?? Error.invalidArchive("invalid inner entry")
            }
            guard entries.count + (rootSeen ? 1 : 0) < maxEntries else {
                throw Error.invalidArchive("too many entries")
            }
            if raw == "." || raw == "./" {
                guard !rootSeen, archive_entry_filetype(entry) == S_IFDIR,
                      archive_entry_hardlink(entry) == nil else {
                    throw Error.invalidArchive("invalid archive root")
                }
                rootSeen = true
                guard archive_read_data_skip(archive) == 0 else {
                    throw stream.error ?? Error.invalidArchive("unreadable entry")
                }
                continue
            }
            let name = try canonical(raw)
            guard entries[name] == nil else { throw Error.invalidArchive("duplicate entry") }
            guard archive_entry_hardlink(entry) == nil else {
                throw Error.invalidArchive("unsupported hard link")
            }
            guard component != "homeassistant" || name == "data" || name == "homeassistant.json" ||
                    name.hasPrefix("data/") else {
                throw Error.invalidArchive("unsupported content")
            }

            let relative: String?
            if component == "homeassistant" {
                if name == "data" || name == "homeassistant.json" {
                    relative = nil
                } else {
                    relative = String(name.dropFirst("data/".count))
                }
            } else {
                relative = name
            }

            let skipped: Bool
            if let relative {
                let lowered = relative.lowercased()
                if component == "homeassistant",
                   lowered == ".ha_restore" || lowered == ".ha_restore_result" {
                    throw Error.invalidArchive("reserved restore path")
                }
                if skipDatabase && databaseFiles.contains(relative) {
                    skipped = true
                } else if preserveBackups && (relative == "backups" || relative.hasPrefix("backups/")) {
                    skipped = true
                } else {
                    skipped = false
                }
            } else {
                skipped = true
            }

            let perm = archive_entry_perm(entry) & 0o777
            let mtime: timespec? = archive_entry_mtime_is_set(entry) != 0
                ? timespec(tv_sec: archive_entry_mtime(entry), tv_nsec: archive_entry_mtime_nsec(entry))
                : nil

            switch archive_entry_filetype(entry) {
            case S_IFDIR:
                entries[name] = "directory"
                if !skipped, let relative {
                    let parts = relative.split(separator: "/").map(String.init)
                    guard !parts.isEmpty, parts.count <= 1024 else {
                        throw Error.invalidArchive("invalid directory path")
                    }
                    let parentFD = try openParentDirectory(root: destination, components: Array(parts.dropLast()))
                    defer { close(parentFD) }
                    guard mkdirat(parentFD, parts.last!, 0o700) == 0 else { throw posixError() }
                    directories.append(DirectoryMetadata(components: parts, mode: perm, mtime: mtime))
                }
            case S_IFREG:
                entries[name] = "file"
                let size = archive_entry_size(entry)
                guard size >= 0, size <= maxBytes - total else {
                    throw Error.invalidArchive("restore size limit exceeded")
                }
                if !skipped, let relative {
                    let parts = relative.split(separator: "/").map(String.init)
                    guard !parts.isEmpty, parts.count <= 1024 else {
                        throw Error.invalidArchive("invalid file path")
                    }
                    let parentFD = try openParentDirectory(root: destination, components: Array(parts.dropLast()))
                    defer { close(parentFD) }
                    let fileFD = openat(parentFD, parts.last!,
                                        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                                        perm)
                    guard fileFD >= 0 else { throw posixError() }
                    defer { close(fileFD) }
                    var remaining = size
                    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                    while remaining > 0 {
                        try Task.checkCancellation()
                        let read = archive_read_data(archive, &buffer, min(buffer.count, Int(remaining)))
                        guard read > 0 else {
                            throw stream.error ?? Error.invalidArchive("incomplete file")
                        }
                        try writeAll(fd: fileFD, bytes: buffer, count: read)
                        remaining -= Int64(read)
                    }
                    guard fchmod(fileFD, perm) == 0 else { throw posixError() }
                    if let mtime { try setTimes(fd: fileFD, mtime: mtime) }
                }
                total += size
            case S_IFLNK:
                guard let value = archive_entry_symlink(entry),
                      let target = String(validatingCString: value),
                      !target.isEmpty, !target.hasPrefix("/") else {
                    throw Error.invalidArchive("unsafe symbolic link")
                }
                let resolved = resolve(target, relativeTo: name)
                guard component != "homeassistant" || resolved.hasPrefix("data/"),
                      component != "ssl" || (resolved != ".." && !resolved.hasPrefix("../")) else {
                    throw Error.invalidArchive("unsafe symbolic link")
                }
                entries[name] = "link"
                if !skipped, let relative {
                    let parts = relative.split(separator: "/").map(String.init)
                    guard !parts.isEmpty, parts.count <= 1024 else {
                        throw Error.invalidArchive("invalid symbolic link path")
                    }
                    let parentFD = try openParentDirectory(root: destination, components: Array(parts.dropLast()))
                    defer { close(parentFD) }
                    guard symlinkat(target, parentFD, parts.last!) == 0 else { throw posixError() }
                }
            default:
                throw Error.invalidArchive("unsupported entry type")
            }
            guard archive_read_data_skip(archive) == 0 else {
                throw stream.error ?? Error.invalidArchive("unreadable entry")
            }
        }
        if let error = stream.error { throw error }
        while try source() != nil { try Task.checkCancellation() }

        for directory in directories.reversed() {
            try Task.checkCancellation()
            let fd = try openParentDirectory(root: destination, components: directory.components)
            defer { close(fd) }
            if let mtime = directory.mtime { try setTimes(fd: fd, mtime: mtime) }
            guard fchmod(fd, directory.mode) == 0 else { throw posixError() }
        }
        return ExtractedResult(size: total, count: entries.count + (rootSeen ? 1 : 0))
    }

    private static func copyDirectoryTree(from source: Int32, to destination: Int32, depth: Int) throws {
        try Task.checkCancellation()
        guard depth <= 128 else { throw Error.invalidDirectory }
        for item in try names(source) {
            try Task.checkCancellation()
            var info = stat()
            guard fstatat(source, item, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                let childSource = openat(source, item, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childSource >= 0 else { throw posixError() }
                defer { close(childSource) }
                var actual = stat()
                guard fstat(childSource, &actual) == 0,
                      actual.st_dev == info.st_dev, actual.st_ino == info.st_ino else {
                    throw Error.invalidDirectory
                }
                guard mkdirat(destination, item, 0o700) == 0 else { throw posixError() }
                let childDestination = openat(destination, item, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childDestination >= 0 else { throw posixError() }
                defer { close(childDestination) }
                try copyDirectoryTree(from: childSource, to: childDestination, depth: depth + 1)
                try setTimes(fd: childDestination, mtime: actual.st_mtimespec)
                guard fchmod(childDestination, actual.st_mode & 0o777) == 0 else { throw posixError() }
            case S_IFREG:
                let input = openat(source, item, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard input >= 0 else { throw posixError() }
                defer { close(input) }
                var actual = stat()
                guard fstat(input, &actual) == 0, actual.st_mode & S_IFMT == S_IFREG,
                      actual.st_dev == info.st_dev, actual.st_ino == info.st_ino else {
                    throw Error.invalidDirectory
                }
                let perm = actual.st_mode & 0o777
                let output = openat(destination, item,
                                    O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, perm)
                guard output >= 0 else { throw posixError() }
                defer { close(output) }
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    try Task.checkCancellation()
                    let count = read(input, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count >= 0 else { throw posixError() }
                    if count == 0 { break }
                    try writeAll(fd: output, bytes: buffer, count: count)
                }
                guard fchmod(output, perm) == 0 else { throw posixError() }
                try setTimes(fd: output, mtime: actual.st_mtimespec)
            case S_IFLNK:
                var bytes = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let count = readlinkat(source, item, &bytes, bytes.count)
                guard count > 0, count < bytes.count else { throw Error.invalidDirectory }
                let target = String(bytes: bytes.prefix(count).map { UInt8(bitPattern: $0) }, encoding: .utf8)
                guard let target else { throw Error.invalidDirectory }
                guard symlinkat(target, destination, item) == 0 else { throw posixError() }
            default:
                throw Error.invalidDirectory
            }
        }
    }

    private static func openParentDirectory(root: Int32, components: [String]) throws -> Int32 {
        var fd = dup(root)
        guard fd >= 0 else { throw posixError() }
        for component in components {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(fd)
            guard next >= 0 else { throw posixError() }
            fd = next
        }
        return fd
    }

    private static func writeAll(fd: Int32, bytes: [UInt8], count: Int) throws {
        var offset = 0
        while offset < count {
            let written = bytes.withUnsafeBytes { pointer in
                Darwin.write(fd, pointer.baseAddress!.advanced(by: offset), count - offset)
            }
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { throw posixError() }
            offset += written
        }
    }

    private static func setTimes(fd: Int32, mtime: timespec) throws {
        var times = [mtime, mtime]
        guard futimens(fd, &times) == 0 else { throw posixError() }
    }

    private static func canonical(_ path: String) throws -> String {
        guard !path.isEmpty, !path.hasPrefix("/") else {
            throw Error.invalidArchive("invalid entry path")
        }
        var path = path
        while path.hasPrefix("./") { path.removeFirst(2) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0 == "." || $0 == ".." }) else {
            throw Error.invalidArchive("invalid entry path")
        }
        let result = parts.filter { !$0.isEmpty }.joined(separator: "/")
        guard !result.isEmpty else { throw Error.invalidArchive("invalid entry path") }
        return result
    }

    private static func resolve(_ target: String, relativeTo name: String) -> String {
        var parts = name.split(separator: "/").map(String.init)
        _ = parts.popLast()
        for part in target.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                if let last = parts.last, last != ".." { _ = parts.popLast() }
                else { parts.append("..") }
            } else {
                parts.append(String(part))
            }
        }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    private static func openPrivateDirectory(_ directory: URL) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        do {
            try checkPrivate(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func openPrivateChild(_ name: String, parent: Int32) throws -> Int32 {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        do {
            try checkPrivate(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func checkPrivate(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw Error.invalidDirectory
        }
    }

    private static func entryExists(_ name: String, parent: Int32) throws -> Bool {
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw posixError()
    }

    private static func names(_ directory: Int32) throws -> [String] {
        let copied = dup(directory)
        guard copied >= 0 else { throw posixError() }
        guard let stream = fdopendir(copied) else {
            let error = posixError()
            close(copied)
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

    private static func disjoint(_ first: String, _ second: String) -> Bool {
        first != second && !first.hasPrefix(second + "/") && !second.hasPrefix(first + "/")
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

private final class RestorerOuterSource {
    let archive: OpaquePointer
    private(set) var remaining: Int64

    init(archive: OpaquePointer, remaining: Int64) {
        self.archive = archive
        self.remaining = remaining
    }

    func next() throws -> Data? {
        if remaining == 0 { return nil }
        return try read(Int(min(remaining, 64 * 1024)))
    }

    func read(_ count: Int) throws -> Data {
        guard count > 0, Int64(count) <= remaining else {
            throw BackupArchiveRestorer.Error.invalidArchive("invalid member length")
        }
        var buffer = [UInt8](repeating: 0, count: count)
        let actual = archive_read_data(archive, &buffer, count)
        guard actual > 0 else {
            throw BackupArchiveRestorer.Error.invalidArchive("incomplete member")
        }
        remaining -= Int64(actual)
        return Data(buffer.prefix(actual))
    }
}

private final class RestorerLimitedStream {
    private let limit: Int64
    private let source: () throws -> Data?
    private var size: Int64 = 0

    init(limit: Int64, source: @escaping () throws -> Data?) {
        self.limit = limit
        self.source = source
    }

    func next() throws -> Data? {
        guard let data = try source() else { return nil }
        guard Int64(data.count) <= limit - size else { throw BackupGzipReader.Error.expandedLimit }
        size += Int64(data.count)
        return data
    }
}

private final class RestorerArchiveStream {
    let source: () throws -> Data?
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1_048_576, alignment: 16)
    var error: (any Swift.Error)?
    var readingHeader = true
    var headerBytes = 0

    init(source: @escaping () throws -> Data?) { self.source = source }
    deinit { buffer.deallocate() }
}

private let restorerArchiveRead: @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?,
                                                 UnsafeMutablePointer<UnsafeRawPointer?>?) -> Int = { _, context, output in
    guard let context, let output else { return -1 }
    let stream = Unmanaged<RestorerArchiveStream>.fromOpaque(context).takeUnretainedValue()
    do {
        try Task.checkCancellation()
        var data = try stream.source()
        while let chunk = data, chunk.isEmpty { data = try stream.source() }
        guard let data else { return 0 }
        guard data.count <= 1_048_576 else {
            throw BackupArchiveRestorer.Error.invalidArchive("invalid stream chunk")
        }
        if stream.readingHeader {
            guard data.count <= 16 * 1024 * 1024 - stream.headerBytes else {
                throw BackupArchiveRestorer.Error.invalidArchive("archive header limit exceeded")
            }
            stream.headerBytes += data.count
        }
        data.copyBytes(to: stream.buffer.assumingMemoryBound(to: UInt8.self), count: data.count)
        output.pointee = UnsafeRawPointer(stream.buffer)
        return data.count
    } catch {
        stream.error = error
        return -1
    }
}
