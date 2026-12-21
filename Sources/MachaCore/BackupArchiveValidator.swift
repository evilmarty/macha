import CBackupArchive
import Darwin
import Foundation

enum BackupArchiveValidator {
    enum Error: LocalizedError {
        case invalidArchive(String)

        var errorDescription: String? {
            switch self {
            case .invalidArchive(let reason): "Invalid restore archive: \(reason)"
            }
        }
    }

    struct Result: Sendable {
        let slug: String
        let size: Int64
        let homeassistantPresent: Bool
        let databasePresent: Bool
        let folders: Set<SupervisorBackupFolder>
        let addons: Set<String>

        var sslPresent: Bool { folders.contains(.ssl) }
    }

    static func validateWithTimeout(
        workspace: URL, seal: SupervisorRestorePipeline.Seal, password: String?,
        maxEntries: Int, maxBytes: Int64,
        currentCoreVersion: String = CoreVersion.minimumSupportedString
    ) async throws -> Result {
        try await withThrowingTaskGroup(of: Result.self) { group in
            group.addTask {
                try validate(
                    workspace: workspace, seal: seal, password: password,
                    maxEntries: maxEntries, maxBytes: maxBytes,
                    currentCoreVersion: currentCoreVersion)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(600))
                throw invalid("validation timed out")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw invalid("validation did not finish") }
            return result
        }
    }

    static func validate(
        workspace: URL, seal: SupervisorRestorePipeline.Seal, password: String?,
        maxEntries: Int, maxBytes: Int64,
        currentCoreVersion: String = CoreVersion.minimumSupportedString
    ) throws -> Result {
        guard maxEntries > 0, maxBytes >= 0 else { throw SupervisorRestorePipeline.Error.invalidLimits }
        let document = try BackupMetadataReader.read(workspace: workspace, seal: seal)
        let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document)
        guard metadata.protected == (password != nil) else { throw invalid("incorrect password state") }
        if let homeassistant = metadata.homeassistant {
            guard supportedVersion(homeassistant.version, currentCoreVersion: currentCoreVersion) else {
                throw invalid("unsupported Home Assistant version")
            }
        }
        let metadataFolders = Set(metadata.folders.compactMap(SupervisorBackupFolder.init(rawValue:)))
        guard metadataFolders.count == metadata.folders.count else { throw invalid("unsupported folder") }
        let (entryAllowance, overflow1) = Int64(maxEntries).multipliedReportingOverflow(by: 10_240)
        let (sum, overflow2) = maxBytes.addingReportingOverflow(entryAllowance)
        let (expandedLimit, overflow3) = sum.addingReportingOverflow(10_485_760)
        guard !overflow1, !overflow2, !overflow3 else { throw SupervisorRestorePipeline.Error.invalidLimits }

        let directory = open(workspace.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw posixError() }
        defer { close(directory) }
        let fd = openat(directory, "archive.tar", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == seal.device, info.st_ino == seal.inode,
            info.st_size == seal.size, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1
        else {
            throw invalid("archive changed")
        }
        guard let outer = archive_read_new() else { throw invalid("cannot open archive") }
        defer { _ = archive_read_free(outer) }
        guard archive_read_support_format_tar(outer) == 0, archive_read_open_fd(outer, fd, 65_536) == 0 else {
            throw invalid("cannot open archive")
        }
        let suffix = metadata.compressed ? ".tar.gz" : ".tar"
        let folderMemberNames: [String: SupervisorBackupFolder] = Dictionary(
            uniqueKeysWithValues: SupervisorBackupFolder.allCases.map { ($0.archiveStem + suffix, $0) }
        )
        let addonMemberNames: [String: String] = Dictionary(
            uniqueKeysWithValues: metadata.addons.map { ($0.slug + suffix, $0.slug) }
        )
        let maxOuterEntries = 2 + SupervisorBackupFolder.allCases.count + metadata.addons.count
        var names = Set<String>()
        var count = 0
        var total: Int64 = 0
        var database = false
        while true {
            try Task.checkCancellation()
            var entry: OpaquePointer?
            let status = archive_read_next_header(outer, &entry)
            if status == 1 { break }
            guard status == 0, let entry, let path = archive_entry_pathname(entry),
                let raw = String(validatingCString: path)
            else { throw invalid("invalid outer entry") }
            let name = try canonical(raw)
            let size = archive_entry_size(entry)
            guard names.count < maxOuterEntries,
                names.insert(name).inserted, archive_entry_filetype(entry) == S_IFREG,
                archive_entry_hardlink(entry) == nil, size > 0
            else { throw invalid("invalid outer entry") }
            let component: String?
            if name == "homeassistant" + suffix {
                component = "homeassistant"
            } else if let folder = folderMemberNames[name] {
                component = folder.archiveStem
            } else if let addonSlug = addonMemberNames[name] {
                component = addonSlug
            } else {
                component = nil
            }
            if let component {
                let source = OuterEntrySource(archive: outer, remaining: size)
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
                    let limited = LimitedStream(limit: expandedLimit, source: plaintext)
                    expanded = { try limited.next() }
                }
                let inner = try validateInner(
                    source: expanded, component: component,
                    maxEntries: maxEntries - count, maxBytes: maxBytes - total)
                count += inner.count
                total += inner.size
                database = database || inner.database
                guard source.remaining == 0 else { throw invalid("incomplete archive member") }
            }
            guard archive_read_data_skip(outer) == 0 else { throw invalid("unreadable outer entry") }
        }
        var expected: Set<String> = ["backup.json"]
        if metadata.homeassistant != nil { expected.insert("homeassistant" + suffix) }
        for folder in metadataFolders { expected.insert(folder.archiveStem + suffix) }
        let metadataAddons = Set(metadata.addons.map(\.slug))
        for addonSlug in metadataAddons { expected.insert(addonSlug + suffix) }
        guard names == expected else { throw invalid("unsupported outer entries") }
        return Result(
            slug: metadata.slug, size: total,
            homeassistantPresent: metadata.homeassistant != nil,
            databasePresent: database,
            folders: metadataFolders,
            addons: metadataAddons)
    }

    private struct InnerResult {
        let size: Int64
        let count: Int
        let database: Bool
    }

    private static func validateInner(
        source: @escaping () throws -> Data?, component: String,
        maxEntries: Int, maxBytes: Int64
    ) throws -> InnerResult {
        let stream = ArchiveStream(source: source)
        guard let archive = archive_read_new() else { throw invalid("cannot open inner archive") }
        defer {
            _ = archive_read_free(archive)
            withExtendedLifetime(stream) {}
        }
        guard archive_read_support_format_tar(archive) == 0,
            archive_read_open(archive, Unmanaged.passUnretained(stream).toOpaque(), nil, archiveRead, nil) == 0
        else {
            throw stream.error ?? invalid("cannot open inner archive")
        }
        var entries: [String: String] = [:]
        var hostNames = Set<String>()
        var links: [String: String] = [:]
        var total: Int64 = 0
        var rootSeen = false
        var metadataBytes = 0
        while true {
            try Task.checkCancellation()
            var entry: OpaquePointer?
            stream.headerBytes = 0
            stream.readingHeader = true
            let status = archive_read_next_header(archive, &entry)
            stream.readingHeader = false
            if status == 1 { break }
            guard status == 0, let entry, let path = archive_entry_pathname(entry),
                let raw = String(validatingCString: path)
            else { throw stream.error ?? invalid("invalid inner entry") }
            guard entries.count + (rootSeen ? 1 : 0) < maxEntries else { throw invalid("too many entries") }
            if raw == "." || raw == "./" {
                guard !rootSeen, archive_entry_filetype(entry) == S_IFDIR,
                    archive_entry_hardlink(entry) == nil
                else { throw invalid("invalid archive root") }
                rootSeen = true
                continue
            }
            let name = try canonical(raw)
            guard name.utf8.count <= 1_048_576,
                name.utf8.count + 256 <= 192 * 1024 * 1024 - metadataBytes
            else {
                throw invalid("archive metadata limit exceeded")
            }
            metadataBytes += name.utf8.count + 256
            guard
                component != "homeassistant" || name == "data" || name == "homeassistant.json"
                    || name.hasPrefix("data/")
            else { throw invalid("unsupported content") }
            guard entries[name] == nil else { throw invalid("duplicate entry") }
            let hostName = try casefold(name)
            guard hostNames.insert(hostName).inserted else { throw invalid("conflicting filesystem paths") }
            if component == "homeassistant" {
                guard hostName != "data/.ha_restore", hostName != "data/.ha_restore_result" else {
                    throw invalid("reserved restore path")
                }
            }
            guard archive_entry_hardlink(entry) == nil else { throw invalid("unsupported hard link") }
            let kind: String
            switch archive_entry_filetype(entry) {
            case S_IFDIR:
                guard name != "homeassistant.json" || component != "homeassistant" else {
                    throw invalid("invalid Home Assistant metadata")
                }
                kind = "directory"
            case S_IFREG:
                kind = "file"
                let size = archive_entry_size(entry)
                guard size >= 0, size <= maxBytes - total else { throw invalid("restore size limit exceeded") }
                let isMetadata = component == "homeassistant" && name == "homeassistant.json"
                guard !isMetadata || size <= 256 * 1024 else { throw invalid("invalid Home Assistant metadata") }
                var remaining = size
                var metadata = Data()
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while remaining > 0 {
                    try Task.checkCancellation()
                    let read = archive_read_data(archive, &buffer, min(buffer.count, Int(remaining)))
                    guard read > 0 else { throw stream.error ?? invalid("incomplete file") }
                    remaining -= Int64(read)
                    if isMetadata { metadata.append(contentsOf: buffer.prefix(read)) }
                }
                if isMetadata {
                    guard (try JSONSerialization.jsonObject(with: metadata)) is [String: Any] else {
                        throw invalid("invalid Home Assistant metadata")
                    }
                }
                total += size
            case S_IFLNK:
                guard name != "homeassistant.json" || component != "homeassistant",
                    let value = archive_entry_symlink(entry), let target = String(validatingCString: value),
                    !target.isEmpty, !target.hasPrefix("/")
                else { throw invalid("unsafe symbolic link") }
                guard target.utf8.count <= 1_048_576,
                    target.utf8.count <= 192 * 1024 * 1024 - metadataBytes
                else {
                    throw invalid("archive metadata limit exceeded")
                }
                metadataBytes += target.utf8.count
                let resolved = resolve(target, relativeTo: name)
                guard component != "homeassistant" || resolved.hasPrefix("data/"),
                    component == "homeassistant" || (resolved != ".." && !resolved.hasPrefix("../"))
                else {
                    throw invalid("unsafe symbolic link")
                }
                links[name] = resolved
                kind = "link"
            default:
                throw invalid("unsupported entry type")
            }
            entries[name] = kind
            guard archive_read_data_skip(archive) == 0 else { throw stream.error ?? invalid("unreadable entry") }
        }
        if let error = stream.error { throw error }
        while try source() != nil { try Task.checkCancellation() }
        guard component != "homeassistant" || entries["data"] == "directory" else {
            throw invalid("missing configuration directory")
        }
        for name in entries.keys {
            try Task.checkCancellation()
            if let separator = name.lastIndex(of: "/") {
                guard entries[String(name[..<separator])] == "directory" else {
                    throw invalid("invalid parent directory")
                }
            }
        }
        for target in links.values {
            try Task.checkCancellation()
            guard entries[target] == "file" else { throw invalid("unsafe symbolic link") }
        }
        let database =
            component == "homeassistant" && ["file", "link"].contains(entries["data/home-assistant_v2.db"] ?? "")
        return InnerResult(size: total, count: entries.count + (rootSeen ? 1 : 0), database: database)
    }

    private static func canonical(_ path: String) throws -> String {
        guard !path.isEmpty, !path.hasPrefix("/") else { throw invalid("invalid entry path") }
        var path = path
        while path.hasPrefix("./") { path.removeFirst(2) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0 == "." || $0 == ".." }) else { throw invalid("invalid entry path") }
        let result = parts.filter { !$0.isEmpty }.joined(separator: "/")
        guard !result.isEmpty else { throw invalid("invalid entry path") }
        return result
    }

    private static func resolve(_ target: String, relativeTo name: String) -> String {
        var parts = name.split(separator: "/").map(String.init)
        _ = parts.popLast()
        for part in target.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                if let last = parts.last, last != ".." { _ = parts.popLast() } else { parts.append("..") }
            } else {
                parts.append(String(part))
            }
        }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    private static func casefold(_ value: String) throws -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in canonicalUnicode17(value).unicodeScalars {
            let value = scalar.value
            let mapped: UInt32
            switch value {
            case 0xa7ce, 0xa7d2, 0xa7d4: mapped = value + 1
            case 0x16ea0...0x16eb8: mapped = value + 0x1b
            default: mapped = value
            }
            scalars.append(Unicode.Scalar(mapped)!)
        }
        let input = Array(String(scalars).utf16)
        guard input.count <= Int(Int32.max) else { throw invalid("entry path too long") }
        var output = [UInt16](repeating: 0, count: max(input.count, 1))
        var length = macha_casefold(input, Int32(input.count), &output, Int32(output.count))
        guard length >= 0 else { throw invalid("cannot normalize entry path") }
        if length > output.count {
            output = [UInt16](repeating: 0, count: Int(length))
            length = macha_casefold(input, Int32(input.count), &output, Int32(output.count))
            guard length >= 0, length <= output.count else { throw invalid("cannot normalize entry path") }
        }
        return canonicalUnicode17(String(decoding: output.prefix(Int(length)), as: UTF16.self))
    }

    // Preserve Unicode 17 collisions when the host ICU only knows Unicode 16.
    private static func canonicalUnicode17(_ value: String) -> String {
        let decomposed = value.decomposedStringWithCanonicalMapping
        guard decomposed.unicodeScalars.contains(where: { unicode17CombiningClass($0.value) != nil }) else {
            return decomposed
        }
        var result = String.UnicodeScalarView()
        var marks: [(scalar: Unicode.Scalar, combiningClass: UInt8, index: Int)] = []
        func flush() {
            marks.sort {
                $0.combiningClass == $1.combiningClass ? $0.index < $1.index : $0.combiningClass < $1.combiningClass
            }
            for mark in marks { result.append(mark.scalar) }
            marks.removeAll(keepingCapacity: true)
        }
        for scalar in decomposed.unicodeScalars {
            let combiningClass = unicode17CombiningClass(scalar.value) ?? macha_combining_class(scalar.value)
            if combiningClass == 0 {
                flush()
                result.append(scalar)
            } else {
                marks.append((scalar, combiningClass, marks.count))
            }
        }
        flush()
        return String(result)
    }

    private static func unicode17CombiningClass(_ scalar: UInt32) -> UInt8? {
        switch scalar {
        case 0x1acf...0x1adc, 0x1ae0...0x1ae5, 0x1ae7...0x1aea,
            0x1e6e3, 0x1e6e6, 0x1e6ee...0x1e6ef, 0x1e6f5:
            230
        case 0x1add, 0x1ae6, 0x10efa, 0x10efb: 220
        case 0x1aeb: 234
        default: nil
        }
    }

    private static func supportedVersion(_ version: String, currentCoreVersion: String) -> Bool {
        let pattern =
            #"^[vV]?([0-9]+(?:\.[0-9]+)*)(?:[._-]?(?:alpha|beta|preview|post|rev|pre|rc|dev|a|b|c|r)[0-9]+(?:[._-]?dev[0-9]+)?(?:\+[A-Za-z0-9.-]+)?|[-+][A-Za-z0-9.-]+(?:\+[A-Za-z0-9.-]+)?)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: version, range: NSRange(version.startIndex..., in: version)),
            let range = Range(match.range(at: 1), in: version)
        else { return false }
        let parts = version[range].split(separator: ".").compactMap { UInt64($0) }
        guard parts.count == version[range].split(separator: ".").count else { return false }
        let suffix = version[range.upperBound...]
        if suffix.hasPrefix("-"), parts.count < 3 {
            let prerelease = #"^-(?:alpha|beta|preview|post|rev|pre|rc|dev|a|b|c|r)[0-9]+(?:\+[A-Za-z0-9.-]+)?$"#
            guard suffix.range(of: prerelease, options: .regularExpression) != nil else { return false }
        }
        let current = currentCoreVersion.split(separator: ".").compactMap { UInt64($0) }
        guard current.count == currentCoreVersion.split(separator: ".").count else { return false }
        for index in 0..<max(parts.count, current.count) {
            let left = index < parts.count ? parts[index] : 0
            let right = index < current.count ? current[index] : 0
            if left != right { return left < right }
        }
        if suffix.range(of: #"\.(?:post|rev|r)[0-9]+\+"#, options: .regularExpression) != nil { return false }
        return true
    }

    private static func invalid(_ reason: String) -> Error { .invalidArchive(reason) }
    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private final class OuterEntrySource {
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
            throw BackupArchiveValidator.Error.invalidArchive("invalid member length")
        }
        var buffer = [UInt8](repeating: 0, count: count)
        let actual = archive_read_data(archive, &buffer, count)
        guard actual > 0 else { throw BackupArchiveValidator.Error.invalidArchive("incomplete member") }
        remaining -= Int64(actual)
        return Data(buffer.prefix(actual))
    }
}

private final class LimitedStream {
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

private final class ArchiveStream {
    let source: () throws -> Data?
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1_048_576, alignment: 16)
    var error: (any Swift.Error)?
    var readingHeader = true
    var headerBytes = 0

    init(source: @escaping () throws -> Data?) { self.source = source }
    deinit { buffer.deallocate() }
}

private let archiveRead:
    @convention(c) (
        OpaquePointer?, UnsafeMutableRawPointer?,
        UnsafeMutablePointer<UnsafeRawPointer?>?
    ) -> Int = { _, context, output in
        guard let context, let output else { return -1 }
        let stream = Unmanaged<ArchiveStream>.fromOpaque(context).takeUnretainedValue()
        do {
            try Task.checkCancellation()
            var data = try stream.source()
            while let chunk = data, chunk.isEmpty { data = try stream.source() }
            guard let data else { return 0 }
            guard data.count <= 1_048_576 else {
                throw BackupArchiveValidator.Error.invalidArchive("invalid stream chunk")
            }
            if stream.readingHeader {
                guard data.count <= 16 * 1024 * 1024 - stream.headerBytes else {
                    throw BackupArchiveValidator.Error.invalidArchive("archive header limit exceeded")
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
