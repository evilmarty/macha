import Darwin
import Foundation

extension SupervisorBackupStorage {
    static func replaceManifest(_ manifest: Manifest, directory: Int32) throws {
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

    func directory(for location: SupervisorBackupLocation) -> Int32 {
        switch location {
        case .local: localFD
        case .cloud: cloudFD
        case .mount: preconditionFailure("Mount locations use URL-based cross-filesystem I/O")
        }
    }

    func archiveName(slug: String, directory: Int32) throws -> String {
        try Self.checkSlug(slug)
        let matches = try Self.names(in: directory).filter {
            directory == localFD ? Self.parsedSlug(from: $0) == slug : $0.hasPrefix("\(slug)-")
        }
        guard matches.count <= 1 else { throw SupervisorBackupStorageError.invalidArchive }
        guard let name = matches.first else { throw POSIXError(.ENOENT) }
        guard try Self.slug(from: name) == slug else { throw SupervisorBackupStorageError.invalidArchive }
        return name
    }

    static func slug(from name: String) throws -> String {
        guard let slug = parsedSlug(from: name) else { throw SupervisorBackupStorageError.invalidArchive }
        return slug
    }

    static func parsedSlug(from name: String) -> String? {
        guard name.utf8.count == 49, name.hasSuffix(".tar") else {
            return nil
        }
        let parts = name.dropLast(4).split(separator: "-", maxSplits: 1)
        guard parts.count == 2, let job = UUID(uuidString: String(parts[1])),
            name == archiveName(slug: String(parts[0]), job: job)
        else {
            return nil
        }
        let slug = String(parts[0])
        guard slug.utf8.count == 8,
            slug.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return slug
    }

    static func openArchive(_ name: String, directory: Int32) throws -> Int32 {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw posixError() }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                info.st_mode & 0o077 == 0, info.st_nlink == 1, info.st_size > 0
            else {
                throw SupervisorBackupStorageError.invalidArchive
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func checkSlug(_ slug: String) throws {
        guard slug.utf8.count == 8,
            slug.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else {
            throw SupervisorBackupStorageError.invalidName
        }
    }

    static func jobName(_ job: UUID) -> String {
        job.uuidString.lowercased()
    }

    static func archiveName(slug: String, job: UUID) -> String {
        "\(slug)-\(jobName(job)).tar"
    }

    static func names(in directory: Int32) throws -> [String] {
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

    static func openDirectory(_ path: String) throws -> Int32 {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        return fd
    }

    static func openChild(_ name: String, parent: Int32) throws -> Int32 {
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

    static func childDirectory(_ name: String, parent: Int32) throws -> Int32 {
        if mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw posixError() }
        return try openChild(name, parent: parent)
    }

    static func checkDirectory(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0
        else { throw SupervisorBackupStorageError.invalidDirectory }
    }

    static func writeNew(_ data: Data, name: String, directory: Int32) throws {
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

    static func readManifest(directory: Int32) throws -> Manifest {
        let fd = openat(directory, "manifest.plist", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 1_048_576
        else {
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

    static func readOptionsIfPresent(directory: Int32) throws -> OptionsRecord? {
        let fd = openat(directory, optionsFilename, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 64 * 1024
        else {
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

    static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
