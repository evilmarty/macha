import CBackupArchive
import CoreFoundation
import Darwin
import Foundation

enum BackupMetadataReader {
    enum Error: Swift.Error {
        case invalidArchive
        case invalidMetadata
    }

    static func read(workspace: URL, seal: SupervisorRestorePipeline.Seal) throws -> Data {
        let directory = open(workspace.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        let fd = openat(directory, "archive.tar", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == seal.device, info.st_ino == seal.inode,
            info.st_size == seal.size, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1
        else {
            throw Error.invalidArchive
        }
        guard let archive = archive_read_new() else { throw Error.invalidArchive }
        defer { _ = archive_read_free(archive) }
        guard archive_read_support_format_tar(archive) == 0, archive_read_open_fd(archive, fd, 4096) == 0 else {
            throw Error.invalidArchive
        }
        var names = Set<String>()
        var document: Data?
        var end: Int64 = 0
        while true {
            try Task.checkCancellation()
            var entry: OpaquePointer?
            let status = archive_read_next_header(archive, &entry)
            if status == 1 { break }
            guard status == 0, let entry, let path = archive_entry_pathname(entry) else {
                throw Error.invalidArchive
            }
            var name = String(cString: path)
            while name.hasPrefix("./") { name.removeFirst(2) }
            let size = archive_entry_size(entry)
            guard Self.isAllowedOuterMember(name),
                names.count < 256,
                names.insert(name).inserted,
                archive_entry_filetype(entry) == S_IFREG, archive_entry_hardlink(entry) == nil,
                size > 0
            else {
                throw Error.invalidArchive
            }
            if name == "backup.json" {
                guard size <= 256 * 1024 else { throw Error.invalidMetadata }
                var data = Data(count: Int(size))
                var consumed = 0
                while consumed < data.count {
                    let remaining = data.count - consumed
                    let count = data.withUnsafeMutableBytes { bytes in
                        archive_read_data(archive, bytes.baseAddress!.advanced(by: consumed), remaining)
                    }
                    guard count > 0 else { throw Error.invalidArchive }
                    consumed += count
                }
                document = data
            }
            guard archive_read_data_skip(archive) == 0 else { throw Error.invalidArchive }
            end = archive_filter_bytes(archive, 0)
            guard end >= 0, end <= seal.size else { throw Error.invalidArchive }
        }
        guard end <= seal.size - 1024, let document else { throw Error.invalidArchive }
        var position = end
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while position < seal.size {
            try Task.checkCancellation()
            let requested = min(buffer.count, Int(seal.size - position))
            let count = pread(fd, &buffer, requested, position)
            if count < 0 && errno == EINTR { continue }
            guard count > 0, buffer.prefix(count).allSatisfy({ $0 == 0 }) else {
                throw Error.invalidArchive
            }
            position += Int64(count)
        }
        return try validate(document, names: names)
    }

    private static func isAllowedOuterMember(_ name: String) -> Bool {
        if allowedOuterMembers.contains(name) { return true }
        guard !name.contains("/") else { return false }
        if name.hasSuffix(".tar.gz") {
            let stem = String(name.dropLast(7))
            return SupervisorAppRecord.validSlug(stem)
        }
        if name.hasSuffix(".tar") {
            let stem = String(name.dropLast(4))
            return SupervisorAppRecord.validSlug(stem)
        }
        return false
    }

    private static let allowedOuterMembers: Set<String> = {
        var result: Set<String> = ["backup.json", "homeassistant.tar", "homeassistant.tar.gz"]
        for folder in SupervisorBackupFolder.allCases {
            result.insert(folder.archiveStem + ".tar")
            result.insert(folder.archiveStem + ".tar.gz")
        }
        return result
    }()

    private static func validate(_ data: Data, names: Set<String>) throws -> Data {
        try DuplicateJSONKeys.check(data)
        guard var metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let version = metadata["version"] as? NSNumber, !isBoolean(version), version == 2,
            let type = metadata["type"] as? String, ["full", "partial"].contains(type),
            let slug = metadata["slug"] as? String, slug.utf8.count == 8,
            slug.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
            let name = metadata["name"] as? String, !name.isEmpty,
            let date = metadata["date"] as? String, validDate(date),
            let compressed = metadata["compressed"] as? NSNumber, isBoolean(compressed),
            let protected = metadata["protected"] as? NSNumber, isBoolean(protected)
        else {
            throw Error.invalidMetadata
        }
        let hasHomeAssistant: Bool
        if let rawHome = metadata["homeassistant"], !(rawHome is NSNull) {
            guard let home = rawHome as? [String: Any], home["version"] is String else {
                throw Error.invalidMetadata
            }
            if let database = home["exclude_database"], !(database is NSNull) {
                guard let value = database as? NSNumber, isBoolean(value) else { throw Error.invalidMetadata }
            }
            hasHomeAssistant = true
        } else {
            hasHomeAssistant = false
        }
        let folders: [SupervisorBackupFolder]
        if let value = metadata["folders"] {
            guard let array = value as? [String] else {
                throw Error.invalidMetadata
            }
            var parsed: [SupervisorBackupFolder] = []
            for item in array {
                guard let folder = SupervisorBackupFolder(rawValue: item), !parsed.contains(folder) else {
                    throw Error.invalidMetadata
                }
                parsed.append(folder)
            }
            folders = parsed
        } else {
            folders = []
            metadata["folders"] = [String]()
        }
        var addonSlugs: [String] = []
        if let value = metadata["addons"] {
            guard let array = value as? [[String: Any]] else { throw Error.invalidMetadata }
            for item in array {
                guard let addonSlug = item["slug"] as? String, SupervisorAppRecord.validSlug(addonSlug),
                    !addonSlugs.contains(addonSlug),
                    let addonName = item["name"] as? String, !addonName.isEmpty,
                    let addonVersion = item["version"] as? String, !addonVersion.isEmpty
                else {
                    throw Error.invalidMetadata
                }
                if let size = item["size"], !(size is NSNull) {
                    guard let num = size as? NSNumber, !isBoolean(num) else { throw Error.invalidMetadata }
                }
                addonSlugs.append(addonSlug)
            }
        } else {
            metadata["addons"] = [[String: Any]]()
        }
        if let value = metadata["repositories"] {
            guard value is [String] else { throw Error.invalidMetadata }
        } else {
            metadata["repositories"] = [String]()
        }
        guard hasHomeAssistant || !folders.isEmpty || !addonSlugs.isEmpty else {
            throw Error.invalidMetadata
        }
        if let extra = metadata["extra"], !(extra is NSNull), !(extra is [String: Any]) {
            throw Error.invalidMetadata
        }
        let suffix = compressed.boolValue ? ".tar.gz" : ".tar"
        var expected: Set<String> = ["backup.json"]
        if hasHomeAssistant { expected.insert("homeassistant" + suffix) }
        for folder in folders { expected.insert(folder.archiveStem + suffix) }
        for addonSlug in addonSlugs { expected.insert(addonSlug + suffix) }
        guard names == expected else { throw Error.invalidArchive }
        let output = try JSONSerialization.data(withJSONObject: metadata)
        guard output.count <= 512 * 1024 else { throw Error.invalidMetadata }
        return output
    }

    private static func isBoolean(_ value: NSNumber) -> Bool {
        CFGetTypeID(value) == CFBooleanGetTypeID()
    }

    private static func validDate(_ value: String) -> Bool {
        let pattern =
            #"^([0-9]{4})(?:-([0-9]{2})-([0-9]{2})|([0-9]{2})([0-9]{2})|-W([0-9]{2})(?:-([1-7]))?|W([0-9]{2})([1-7])?)(?:[\s\S](.+))?$"#
        guard let parts = match(pattern, value), let year = parts[0].flatMap(Int.init),
            year > 0
        else { return false }
        if let month = (parts[1] ?? parts[3]).flatMap(Int.init),
            let day = (parts[2] ?? parts[4]).flatMap(Int.init)
        {
            guard (1...12).contains(month) else { return false }
            let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard day > 0, day <= days[month - 1] else { return false }
        } else {
            guard let week = (parts[5] ?? parts[7]).flatMap(Int.init), (1...53).contains(week) else {
                return false
            }
            var calendar = Calendar(identifier: .iso8601)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            var components = DateComponents()
            components.yearForWeekOfYear = year
            components.weekOfYear = week
            let weekday = (parts[6] ?? parts[8]).flatMap(Int.init) ?? 1
            components.weekday = weekday % 7 + 1
            guard let date = calendar.date(from: components),
                calendar.component(.yearForWeekOfYear, from: date) == year,
                calendar.component(.weekOfYear, from: date) == week,
                (1...9999).contains(calendar.component(.year, from: date))
            else { return false }
        }
        guard let time = parts[9] else { return true }
        let patternTime =
            #"^([0-9]{2})(?::([0-9]{2})(?::([0-9]{2}))?|([0-9]{2})([0-9]{2})?)?(?:[.,][0-9]+)?(Z|[+-].+)?$"#
        guard let clock = match(patternTime, time), validClock(clock, start: 0) else { return false }
        guard let zone = clock[5], zone != "Z" else { return true }
        let patternZone = #"^[+-]([0-9]{2})(?::([0-9]{2})(?::([0-9]{2}))?|([0-9]{2})([0-9]{2})?)?(?:[.,][0-9]+)?$"#
        guard let offset = match(patternZone, zone) else { return false }
        return validClock(offset, start: 0)
    }

    private static func validClock(_ parts: [String?], start: Int) -> Bool {
        guard let hour = parts[start].flatMap(Int.init), hour < 24 else { return false }
        let minute = (parts[start + 1] ?? parts[start + 3]).flatMap(Int.init) ?? 0
        let second = (parts[start + 2] ?? parts[start + 4]).flatMap(Int.init) ?? 0
        return minute < 60 && second < 60
    }

    private static func match(_ pattern: String, _ value: String) -> [String?]? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
            let result = expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
            let whole = Range(result.range, in: value), whole == value.startIndex..<value.endIndex
        else {
            return nil
        }
        return (1..<result.numberOfRanges).map { index in
            Range(result.range(at: index), in: value).map { String(value[$0]) }
        }
    }
}

private struct DuplicateJSONKeys {
    private let bytes: [UInt8]
    private var offset = 0

    static func check(_ data: Data) throws {
        var parser = Self(bytes: Array(data))
        try parser.value(depth: 0)
        parser.whitespace()
        guard parser.offset == parser.bytes.count else { throw BackupMetadataReader.Error.invalidMetadata }
    }

    private mutating func value(depth: Int) throws {
        guard depth < 256 else { throw BackupMetadataReader.Error.invalidMetadata }
        whitespace()
        guard offset < bytes.count else { throw BackupMetadataReader.Error.invalidMetadata }
        switch bytes[offset] {
        case 123:
            offset += 1
            whitespace()
            if take(125) { return }
            var keys = Set<String>()
            repeat {
                whitespace()
                let key = try string()
                guard keys.insert(key).inserted else { throw BackupMetadataReader.Error.invalidMetadata }
                whitespace()
                guard take(58) else { throw BackupMetadataReader.Error.invalidMetadata }
                try value(depth: depth + 1)
                whitespace()
                if take(125) { return }
                guard take(44) else { throw BackupMetadataReader.Error.invalidMetadata }
            } while true
        case 91:
            offset += 1
            whitespace()
            if take(93) { return }
            repeat {
                try value(depth: depth + 1)
                whitespace()
                if take(93) { return }
                guard take(44) else { throw BackupMetadataReader.Error.invalidMetadata }
            } while true
        case 34:
            _ = try string()
        default:
            let start = offset
            while offset < bytes.count && ![44, 93, 125, 32, 9, 10, 13].contains(bytes[offset]) {
                offset += 1
            }
            guard offset > start else { throw BackupMetadataReader.Error.invalidMetadata }
        }
    }

    private mutating func string() throws -> String {
        guard offset < bytes.count, bytes[offset] == 34 else { throw BackupMetadataReader.Error.invalidMetadata }
        let start = offset
        offset += 1
        while offset < bytes.count {
            if bytes[offset] == 92 {
                offset += 2
            } else if bytes[offset] == 34 {
                offset += 1
                return try JSONDecoder().decode(String.self, from: Data(bytes[start..<offset]))
            } else {
                offset += 1
            }
        }
        throw BackupMetadataReader.Error.invalidMetadata
    }

    private mutating func whitespace() {
        while offset < bytes.count && [32, 9, 10, 13].contains(bytes[offset]) { offset += 1 }
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard offset < bytes.count, bytes[offset] == byte else { return false }
        offset += 1
        return true
    }
}
