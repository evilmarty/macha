import Darwin
import Foundation

enum BackupArchiveCreator {
    enum Error: LocalizedError {
        case invalidRequest
        case invalidDirectory
        case archiveTooLarge
        case timedOut
        case writeFailed
        case cleanup(String)

        var errorDescription: String? {
            switch self {
            case .invalidRequest: "Invalid backup archive request."
            case .invalidDirectory: "Invalid backup archive directory."
            case .archiveTooLarge: "The backup archive exceeds its maximum size."
            case .timedOut: "The backup archive timed out."
            case .writeFailed: "The backup archive could not be written."
            case .cleanup(let message): "The backup archive could not be cleaned up: \(message)"
            }
        }
    }

    static func createWithTimeout(
        workspace: URL, source: URL, ssl: URL? = nil,
        folders: [SupervisorBackupFolder: URL] = [:],
        addons: [SupervisorAppBackup.StagedApp] = [],
        coreVersion: String = CoreVersion.minimumSupportedString,
        request: Data, maximumBytes: UInt64
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try create(
                    workspace: workspace, source: source, ssl: ssl, folders: folders,
                    addons: addons, coreVersion: coreVersion, request: request, maximumBytes: maximumBytes)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(600))
                throw Error.timedOut
            }
            defer { group.cancelAll() }
            guard try await group.next() != nil else { throw Error.writeFailed }
        }
    }

    private struct Request: Decodable {
        struct AddonInput: Decodable {
            let slug: String
            let name: String
            let version: String
        }

        let name: String
        let slug: String
        let date: String
        let extra: [String: SupervisorBackupExtraValue]
        let password: String?
        let type: SupervisorBackupType
        let compressed: Bool
        let includeHomeAssistant: Bool
        let includeDatabase: Bool
        let folders: [SupervisorBackupFolder]
        let addons: [AddonInput]
        let repositories: [String]

        enum CodingKeys: String, CodingKey, CaseIterable {
            case name, slug, date, extra, password, type, compressed, folders, addons, repositories
            case includeHomeAssistant = "include_homeassistant"
            case includeDatabase = "include_database"
            case includeSSL = "include_ssl"
        }

        private static let legacyKeys: Set<String> = [
            "name", "slug", "date", "extra", "password", "include_database", "include_ssl",
        ]
        private static let extendedRequiredKeys: Set<String> = [
            "name", "slug", "date", "extra", "password", "type", "compressed",
            "include_homeassistant", "include_database", "folders",
        ]
        private static let extendedOptionalKeys: Set<String> = ["addons", "repositories"]

        init(from decoder: any Decoder) throws {
            let all = try decoder.container(keyedBy: AnyKey.self)
            let keySet = Set(all.allKeys.map(\.stringValue))
            let isLegacy = keySet == Self.legacyKeys
            let isExtended =
                Self.extendedRequiredKeys.isSubset(of: keySet)
                && keySet.isSubset(of: Self.extendedRequiredKeys.union(Self.extendedOptionalKeys))
            guard isLegacy || isExtended else {
                throw Error.invalidRequest
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            name = try values.decode(String.self, forKey: .name)
            slug = try values.decode(String.self, forKey: .slug)
            date = try values.decode(String.self, forKey: .date)
            extra = try values.decode([String: SupervisorBackupExtraValue].self, forKey: .extra)
            password = try values.decodeIfPresent(String.self, forKey: .password)
            includeDatabase = try values.decode(Bool.self, forKey: .includeDatabase)
            if isLegacy {
                type = .partial
                compressed = true
                includeHomeAssistant = true
                let includeSSL = try values.decode(Bool.self, forKey: .includeSSL)
                folders = includeSSL ? [.ssl] : []
                addons = []
                repositories = []
            } else {
                let rawType = try values.decode(String.self, forKey: .type)
                guard let parsedType = SupervisorBackupType(rawValue: rawType) else {
                    throw Error.invalidRequest
                }
                type = parsedType
                compressed = try values.decode(Bool.self, forKey: .compressed)
                includeHomeAssistant = try values.decode(Bool.self, forKey: .includeHomeAssistant)
                let rawFolders = try values.decode([String].self, forKey: .folders)
                var parsedFolders: [SupervisorBackupFolder] = []
                for raw in rawFolders {
                    guard let folder = SupervisorBackupFolder(rawValue: raw),
                        !parsedFolders.contains(folder)
                    else {
                        throw Error.invalidRequest
                    }
                    parsedFolders.append(folder)
                }
                folders = parsedFolders
                let rawAddons = try values.decodeIfPresent([AddonInput].self, forKey: .addons) ?? []
                var seenAddons = Set<String>()
                for addon in rawAddons {
                    guard SupervisorAppRecord.validSlug(addon.slug),
                        !addon.name.isEmpty, !addon.version.isEmpty,
                        seenAddons.insert(addon.slug).inserted
                    else {
                        throw Error.invalidRequest
                    }
                }
                addons = rawAddons
                repositories = try values.decodeIfPresent([String].self, forKey: .repositories) ?? []
            }
            guard !name.isEmpty, !date.isEmpty, slug.utf8.count == 8,
                slug.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                includeHomeAssistant || !folders.isEmpty || !addons.isEmpty
            else {
                throw Error.invalidRequest
            }
        }
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) {
            self.stringValue = stringValue
            intValue = nil
        }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    static func create(
        workspace: URL, source: URL, ssl: URL? = nil,
        folders: [SupervisorBackupFolder: URL] = [:],
        addons: [SupervisorAppBackup.StagedApp] = [],
        coreVersion: String = CoreVersion.minimumSupportedString,
        request: Data, maximumBytes: UInt64
    ) throws {
        guard request.count <= 64 * 1024 else { throw ArchiveHelper.Error.requestTooLarge }
        let input = try JSONDecoder().decode(Request.self, from: request)
        var folderURLs = folders
        if let ssl, folderURLs[.ssl] == nil {
            folderURLs[.ssl] = ssl
        }
        let stagedAddonMap = Dictionary(uniqueKeysWithValues: addons.map { ($0.slug, $0) })
        let outputPath = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.path
        if input.includeHomeAssistant {
            guard disjoint(outputPath, sourcePath) else { throw Error.invalidDirectory }
        }
        var folderPaths: [(SupervisorBackupFolder, String, URL)] = []
        for folder in input.folders {
            guard let url = folderURLs[folder] else { throw Error.invalidDirectory }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard disjoint(path, outputPath) else { throw Error.invalidDirectory }
            if input.includeHomeAssistant {
                guard disjoint(path, sourcePath) else { throw Error.invalidDirectory }
            }
            for (_, existingPath, _) in folderPaths {
                guard disjoint(path, existingPath) else { throw Error.invalidDirectory }
            }
            folderPaths.append((folder, path, url))
        }
        var addonPaths: [(Request.AddonInput, String, URL)] = []
        for addon in input.addons {
            guard let staged = stagedAddonMap[addon.slug] else { throw Error.invalidDirectory }
            let path = staged.directory.resolvingSymlinksInPath().standardizedFileURL.path
            guard disjoint(path, outputPath) else { throw Error.invalidDirectory }
            addonPaths.append((addon, path, staged.directory))
        }
        let outputDirectory = try openDirectory(workspace)
        defer { close(outputDirectory) }
        let sourceDirectory: Int32?
        if input.includeHomeAssistant {
            sourceDirectory = try openDirectory(source)
        } else {
            sourceDirectory = nil
        }
        defer { if let sourceDirectory { close(sourceDirectory) } }
        var folderDescriptors: [(SupervisorBackupFolder, Int32)] = []
        defer { for (_, fd) in folderDescriptors { close(fd) } }
        for (folder, _, url) in folderPaths {
            folderDescriptors.append((folder, try openDirectory(url)))
        }
        var addonDescriptors: [(Request.AddonInput, Int32, Double)] = []
        defer { for (_, fd, _) in addonDescriptors { close(fd) } }
        for (addon, _, url) in addonPaths {
            let sizeMB = Self.directorySizeMB(url)
            addonDescriptors.append((addon, try openDirectory(url), sizeMB))
        }
        let fd = openat(outputDirectory, "archive.tar", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posix() }
        defer { close(fd) }
        do {
            let output = Output(fd: fd, limit: maximumBytes)
            let homeassistantMetadata: Any =
                input.includeHomeAssistant
                ? ["exclude_database": !input.includeDatabase, "version": coreVersion]
                : NSNull()
            let addonsMetadata: [[String: Any]] = addonDescriptors.map { addon, _, sizeMB in
                [
                    "name": addon.name,
                    "size": sizeMB,
                    "slug": addon.slug,
                    "version": addon.version,
                ]
            }
            let metadata: [String: Any] = [
                "addons": addonsMetadata,
                "compressed": input.compressed,
                "date": input.date,
                "extra": input.extra.mapValues(\.jsonObject),
                "folders": input.folders.map(\.rawValue),
                "homeassistant": homeassistantMetadata,
                "name": input.name,
                "protected": input.password != nil,
                "repositories": input.repositories,
                "slug": input.slug,
                "type": input.type.rawValue,
                "version": 2,
            ]
            let document = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
            try output.member(name: "./backup.json", bytes: document)
            let suffix = input.compressed ? ".tar.gz" : ".tar"
            if let sourceDirectory {
                try output.component(
                    name: "./homeassistant\(suffix)", password: input.password,
                    compressed: input.compressed
                ) { writer in
                    try BackupArchiveSource.add(
                        directory: sourceDirectory, name: "data",
                        excludeDatabase: !input.includeDatabase,
                        excludeConfigurationPaths: true, to: writer)
                }
            }
            for (folder, folderFD) in folderDescriptors {
                try output.component(
                    name: "./\(folder.archiveStem)\(suffix)", password: input.password,
                    compressed: input.compressed
                ) { writer in
                    try BackupArchiveSource.add(
                        directory: folderFD, name: ".", excludeDatabase: false,
                        excludeConfigurationPaths: false, to: writer)
                }
            }
            for (addon, addonFD, _) in addonDescriptors {
                try output.component(
                    name: "./\(addon.slug)\(suffix)", password: input.password,
                    compressed: input.compressed
                ) { writer in
                    try BackupArchiveSource.add(
                        directory: addonFD, name: ".", excludeDatabase: false,
                        excludeConfigurationPaths: false, to: writer)
                }
            }
            try output.write(Data(repeating: 0, count: 1024))
            guard fsync(fd) == 0, fsync(outputDirectory) == 0 else { throw posix() }
        } catch {
            let original = error
            guard unlinkat(outputDirectory, "archive.tar", 0) == 0, fsync(outputDirectory) == 0 else {
                throw Error.cleanup("\(original.localizedDescription); \(posix().localizedDescription)")
            }
            throw original
        }
    }

    private static func directorySizeMB(_ url: URL) -> Double {
        guard
            let enumerator = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
            )
        else { return 0.0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                values.isRegularFile == true, let size = values.fileSize
            else { continue }
            total += Int64(size)
        }
        return (Double(total) / 1_048_576 * 100).rounded() / 100
    }

    final class Output {
        let fd: Int32
        let limit: UInt64
        var offset: UInt64 = 0

        init(fd: Int32, limit: UInt64) {
            self.fd = fd
            self.limit = limit
        }

        func write(_ data: Data) throws {
            try Task.checkCancellation()
            let (end, overflow) = offset.addingReportingOverflow(UInt64(data.count))
            guard !overflow, end <= limit, end <= UInt64(Int64.max) else { throw Error.archiveTooLarge }
            try writeAt(data, position: offset)
            offset = end
        }

        func writeAt(_ data: Data, position: UInt64) throws {
            try data.withUnsafeBytes { bytes in
                var written = 0
                while written < bytes.count {
                    try Task.checkCancellation()
                    let count = pwrite(
                        fd, bytes.baseAddress!.advanced(by: written), bytes.count - written,
                        off_t(position) + off_t(written))
                    if count < 0 && errno == EINTR { continue }
                    if count < 0 { throw posix() }
                    guard count > 0 else { throw Error.writeFailed }
                    written += count
                }
            }
        }

        func member(name: String, bytes: Data) throws {
            try write(header(name: name, size: UInt64(bytes.count)))
            try write(bytes)
            try padding(bytes.count)
        }

        func component(
            name: String, password: String?, compressed: Bool = true,
            contents: (BackupTarWriter) throws -> Void
        ) throws {
            let headerPosition = offset
            try write(header(name: name, size: 0))
            let start = offset
            let encryptor: SecureTarWriter?
            if let password {
                encryptor = try SecureTarWriter(password: password, write: write) { size in
                    var bigEndian = size.bigEndian
                    try withUnsafeBytes(of: &bigEndian) { try self.writeAt(Data($0), position: start + 16) }
                }
            } else {
                encryptor = nil
            }
            let writer = try BackupTarWriter(compressed: compressed) { bytes in
                if let encryptor { try encryptor.append(bytes) } else { try self.write(bytes) }
            }
            try contents(writer)
            try writer.finish()
            try encryptor?.finish()
            let size = offset - start
            try writeAt(header(name: name, size: size), position: headerPosition)
            try padding(Int(size % 512))
        }

        func padding(_ size: Int) throws {
            let padding = (512 - size % 512) % 512
            if padding > 0 { try write(Data(repeating: 0, count: padding)) }
        }

        func header(name: String, size: UInt64) throws -> Data {
            guard name.utf8.count < 100 else { throw Error.writeFailed }
            var bytes = [UInt8](repeating: 0, count: 512)
            bytes.replaceSubrange(0..<name.utf8.count, with: name.utf8)
            func octal(_ value: UInt64, _ range: Range<Int>) throws {
                let text = String(value, radix: 8)
                guard text.count < range.count else { throw Error.writeFailed }
                let field = String(repeating: "0", count: range.count - 1 - text.count) + text + "\0"
                bytes.replaceSubrange(range, with: field.utf8)
            }
            try octal(0o600, 100..<108)
            try octal(0, 108..<116)
            try octal(0, 116..<124)
            if size < 0o100000000000 {
                try octal(size, 124..<136)
            } else {
                var number = size
                for index in (124..<136).reversed() {
                    bytes[index] = UInt8(truncatingIfNeeded: number)
                    number >>= 8
                }
                bytes[124] |= 0x80
            }
            try octal(UInt64(Date().timeIntervalSince1970), 136..<148)
            bytes.replaceSubrange(148..<156, with: repeatElement(32, count: 8))
            bytes[156] = 48
            bytes.replaceSubrange(257..<265, with: Array("ustar\0".utf8) + Array("00".utf8))
            let checksum = bytes.reduce(UInt64(0)) { $0 + UInt64($1) }
            try octal(checksum, 148..<156)
            return Data(bytes)
        }
    }

    private static func openDirectory(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posix() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw Error.invalidDirectory
        }
        return fd
    }

    private static func disjoint(_ first: String, _ second: String) -> Bool {
        first != second && !first.hasPrefix(second + "/") && !second.hasPrefix(first + "/")
    }

    private static func posix() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
