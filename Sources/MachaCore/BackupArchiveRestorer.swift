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
            try names(parentFD) == ["candidate"]
        else {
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
            disjoint(parentPath, sslSourcePath)
        else {
            throw Error.invalidDirectory
        }
        for reserved in [".HA_RESTORE", ".HA_RESTORE_RESULT"] {
            guard try !entryExists(reserved, parent: candidateFD),
                try !entryExists(reserved, parent: homeassistantFD)
            else {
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
            info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1
        else {
            throw SupervisorRestorePipeline.Error.changedArchive
        }
        guard let outer = archive_read_new() else { throw Error.invalidArchive("cannot open archive") }
        defer { _ = archive_read_free(outer) }
        guard archive_read_support_format_tar(outer) == 0,
            archive_read_open_fd(outer, fd, 65_536) == 0
        else {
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
                let raw = String(validatingCString: path)
            else {
                throw Error.invalidArchive("invalid outer entry")
            }
            let name = try canonical(raw)
            let size = archive_entry_size(entry)
            guard namesSeen.count < 2 + SupervisorBackupFolder.allCases.count + metadata.addons.count,
                namesSeen.insert(name).inserted,
                archive_entry_filetype(entry) == S_IFREG,
                archive_entry_hardlink(entry) == nil, size > 0
            else {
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
            info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1
        else {
            throw SupervisorRestorePipeline.Error.changedArchive
        }
        guard let outer = archive_read_new() else { throw Error.invalidArchive("cannot open archive") }
        defer { _ = archive_read_free(outer) }
        guard archive_read_support_format_tar(outer) == 0,
            archive_read_open_fd(outer, fd, 65_536) == 0
        else {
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
                    let raw = String(validatingCString: path)
                else {
                    throw Error.invalidArchive("invalid outer entry")
                }
                let name = try canonical(raw)
                let size = archive_entry_size(entry)
                guard namesSeen.count < 2 + SupervisorBackupFolder.allCases.count + metadata.addons.count,
                    namesSeen.insert(name).inserted,
                    archive_entry_filetype(entry) == S_IFREG,
                    archive_entry_hardlink(entry) == nil, size > 0
                else {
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

        let stagingRoot = workspace.appendingPathComponent(
            "addons-restore-\(UUID().uuidString.lowercased())", isDirectory: true)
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
                info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1
            else {
                throw SupervisorRestorePipeline.Error.changedArchive
            }
            guard let outer = archive_read_new() else { throw Error.invalidArchive("cannot open archive") }
            defer { _ = archive_read_free(outer) }
            guard archive_read_support_format_tar(outer) == 0,
                archive_read_open_fd(outer, fd, 65_536) == 0
            else {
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
                    let raw = String(validatingCString: path)
                else {
                    throw Error.invalidArchive("invalid outer entry")
                }
                let name = try canonical(raw)
                let size = archive_entry_size(entry)
                guard namesSeen.count < maxOuterEntries,
                    namesSeen.insert(name).inserted,
                    archive_entry_filetype(entry) == S_IFREG,
                    archive_entry_hardlink(entry) == nil, size > 0
                else {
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

}
