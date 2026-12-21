import CoreFoundation
import Darwin
import Foundation

actor SupervisorSecurityEndpoint {
    struct Configuration: Codable, Equatable, Sendable {
        var pwned: Bool
        var forceSecurity: Bool

        init(pwned: Bool = true, forceSecurity: Bool = false) {
            self.pwned = pwned
            self.forceSecurity = forceSecurity
        }
    }

    private let storageDirectory: URL?
    private var configuration: Configuration

    init(directory: URL? = nil) {
        self.storageDirectory = directory
        self.configuration = directory.flatMap(Self.loadStored) ?? Configuration()
    }

    func isPwnedEnabled() -> Bool {
        configuration.pwned
    }

    func response(to request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard request.range == nil, request.upload == nil,
            let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil, url.query == nil,
            url.fragment == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid security request")
        }
        switch url.path {
        case "/security/info":
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid security request") }
            return json([
                "result": "ok",
                "data": [
                    "pwned": configuration.pwned,
                    "force_security": configuration.forceSecurity,
                ],
            ])
        case "/security/options":
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return updateOptions(request)
        case "/security/integrity":
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(410, "Integrity check feature has been removed.")
        default:
            return .error(404, "Not Found")
        }
    }

    private func updateOptions(_ request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard !request.body.isEmpty,
            let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
            Set(body.keys).isSubset(of: ["pwned", "force_security"])
        else {
            return .error(400, "Invalid security options")
        }
        var updated = configuration
        if let rawPwned = body["pwned"] {
            guard let number = rawPwned as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return .error(400, "Invalid pwned option")
            }
            updated.pwned = number.boolValue
        }
        if let rawForce = body["force_security"] {
            guard let number = rawForce as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return .error(400, "Invalid force_security option")
            }
            updated.forceSecurity = number.boolValue
        }
        configuration = updated
        persist()
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func validEmptyBody(_ body: Data) -> Bool {
        if body.isEmpty { return true }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return object.isEmpty
    }

    private func json(_ object: [String: Any]) -> SupervisorHTTPResponse {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return .error(500, "Failed to encode response")
        }
        return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: data)
    }

    private func persist() {
        guard let directory = storageDirectory else { return }
        do {
            let data = try JSONEncoder().encode(configuration)
            try Self.savePrivateFile(data, named: "security.json", in: directory)
        } catch {
            UnifiedLogging.supervisor.error("unable to save security configuration")
        }
    }

    private static func loadStored(in directory: URL) -> Configuration? {
        guard let data = readPrivateFile(named: "security.json", in: directory) else { return nil }
        return try? JSONDecoder().decode(Configuration.self, from: data)
    }

    private static func readPrivateFile(named name: String, in directory: URL) -> Data? {
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return nil }
        defer { close(dirFD) }
        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0, dirStat.st_uid == getuid(), dirStat.st_mode & 0o077 == 0 else { return nil }
        let fileFD = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileFD >= 0 else { return nil }
        defer { close(fileFD) }
        var fileStat = stat()
        guard fstat(fileFD, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFREG,
            fileStat.st_uid == getuid(), fileStat.st_mode & 0o077 == 0
        else { return nil }
        let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: false)
        return try? handle.readToEnd()
    }

    private static func savePrivateFile(_ data: Data, named name: String, in directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(dirFD) }
        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0, dirStat.st_uid == getuid(), dirStat.st_mode & 0o077 == 0 else {
            throw POSIXError(.EACCES)
        }
        let tempName = ".\(name).\(UUID().uuidString).tmp"
        let fileFD = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fileFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var unlinked = false
        defer {
            close(fileFD)
            if !unlinked { _ = unlinkat(dirFD, tempName, 0) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = write(fileFD, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += n
            }
        }
        guard fcntl(fileFD, F_FULLFSYNC) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard renameat(dirFD, tempName, dirFD, name) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        unlinked = true
        _ = fsync(dirFD)
    }
}
