import CryptoKit
import Darwin
import Foundation

actor SupervisorAuthEndpoint {
    struct User: Codable, Equatable, Sendable {
        let username: String
        let name: String?
        let isOwner: Bool
        let isActive: Bool
        let localOnly: Bool
        let groupIDs: [String]

        enum CodingKeys: String, CodingKey {
            case username, name
            case isOwner = "is_owner"
            case isActive = "is_active"
            case localOnly = "local_only"
            case groupIDs = "group_ids"
        }

        var json: [String: Any] {
            [
                "username": username,
                "name": name as Any? ?? NSNull(),
                "is_owner": isOwner,
                "is_active": isActive,
                "local_only": localOnly,
                "group_ids": groupIDs,
            ]
        }
    }

    private struct CacheEntry: Codable, Equatable {
        let password: String
        let groupIDs: [String]

        enum CodingKeys: String, CodingKey {
            case password
            case groupIDs = "group_ids"
        }
    }

    typealias ListUsers = @Sendable () async throws -> [User]

    private static let cacheFileName = "auth.json"
    private static let realmHeaders: [String: String] = [
        "WWW-Authenticate": #"Basic realm="Home Assistant Authentication""#
    ]

    private let directory: URL?
    private let coreRequest: SupervisorHTTPTransport.Handler
    private let listUsers: ListUsers
    private var cache: [String: CacheEntry]
    private var refreshing: Set<String> = []

    init(
        directory: URL? = nil,
        coreRequest: @escaping SupervisorHTTPTransport.Handler,
        listUsers: @escaping ListUsers = { [] }
    ) {
        self.directory = directory
        self.coreRequest = coreRequest
        self.listUsers = listUsers
        self.cache = directory.flatMap { Self.loadCache(directory: $0) } ?? [:]
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard let target = URLComponents(string: request.target),
            target.scheme == nil, target.host == nil,
            target.percentEncodedPath == target.path
        else {
            return .error(400, "Invalid request target")
        }
        switch target.path {
        case "/auth":
            guard request.method == "GET" || request.method == "POST" else {
                return .error(405, "Method not allowed")
            }
            return .error(403, "Can't use Home Assistant auth!")
        case "/auth/reset":
            return await resetPassword(request)
        case "/auth/cache":
            return clearCache(request)
        case "/auth/list":
            return await handleListUsers(request)
        default:
            return .error(404, "Not Found")
        }
    }

    func authenticate(request: SupervisorHTTPRequest, appSlug: String) async -> SupervisorHTTPResponse {
        guard request.method == "GET" || request.method == "POST" else {
            return .error(405, "Method not allowed")
        }
        guard request.range == nil, request.upload == nil else {
            return .error(400, "Invalid auth request")
        }

        if let authHeader = request.forwardHeaders["authorization"],
            let space = authHeader.firstIndex(of: " "),
            authHeader[..<space].lowercased() == "basic"
        {
            let encoded = String(authHeader[authHeader.index(after: space)...])
                .trimmingCharacters(in: .whitespaces)
            guard let decodedData = Data(base64Encoded: encoded),
                let decoded = String(data: decodedData, encoding: .utf8),
                let colon = decoded.firstIndex(of: ":")
            else {
                return Self.unauthorized(includeRealm: true)
            }
            let username = String(decoded[..<colon])
            let password = String(decoded[decoded.index(after: colon)...])
            return await verifyLogin(
                appSlug: appSlug, username: username, password: password,
                includeRealmOnUnauthorized: true)
        }

        let mediaType = request.contentType?
            .split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased()

        if mediaType == "application/json" {
            guard let raw = try? JSONSerialization.jsonObject(with: request.body),
                let object = raw as? [String: Any]
            else {
                return .error(400, "Invalid json")
            }
            guard let username = (object["username"] ?? object["user"]) as? String,
                let password = object["password"] as? String
            else {
                return Self.errorResponse(400, "Invalid username or password value", headers: Self.realmHeaders)
            }
            return await verifyLogin(
                appSlug: appSlug, username: username, password: password,
                includeRealmOnUnauthorized: false)
        }

        if mediaType == "application/x-www-form-urlencoded" {
            guard let form = Self.parseFormURLEncoded(request.body),
                let username = form["username"] ?? form["user"],
                let password = form["password"]
            else {
                return Self.errorResponse(400, "Invalid username or password value", headers: Self.realmHeaders)
            }
            return await verifyLogin(
                appSlug: appSlug, username: username, password: password,
                includeRealmOnUnauthorized: false)
        }

        return Self.unauthorized(includeRealm: true)
    }

    private func verifyLogin(
        appSlug: String, username: String, password: String,
        includeRealmOnUnauthorized: Bool
    ) async -> SupervisorHTTPResponse {
        let cached = checkCache(username: username, password: password)
        let coreRunning = await checkCoreRunning()
        if !coreRunning {
            guard let cached else {
                return Self.unauthorized(includeRealm: includeRealmOnUnauthorized)
            }
            return Self.success(["group_ids": cached])
        }

        if let cached {
            if !refreshing.contains(username) {
                refreshing.insert(username)
                Task {
                    await self.refreshCachedLogin(appSlug: appSlug, username: username, password: password)
                }
            }
            return Self.success(["group_ids": cached])
        }

        switch await backendLogin(appSlug: appSlug, username: username, password: password) {
        case .authenticated(let groupIDs):
            return Self.success(["group_ids": groupIDs])
        case .unauthorized:
            return Self.unauthorized(includeRealm: includeRealmOnUnauthorized)
        case .failed:
            return .error(502, "Unable to validate authentication with Home Assistant")
        }
    }

    private func refreshCachedLogin(appSlug: String, username: String, password: String) async {
        defer { refreshing.remove(username) }
        _ = await backendLogin(appSlug: appSlug, username: username, password: password)
    }

    private enum BackendLoginResult {
        case authenticated([String])
        case unauthorized
        case failed
    }

    private func checkCoreRunning() async -> Bool {
        let response = await coreRequest(
            SupervisorHTTPRequest(
                method: "GET", target: "/api/", range: nil, body: Data()
            ))
        return response.status == 200
    }

    private func backendLogin(appSlug: String, username: String, password: String) async -> BackendLoginResult {
        guard
            let body = try? JSONSerialization.data(withJSONObject: [
                "username": username,
                "password": password,
                "addon": appSlug,
            ])
        else {
            return .failed
        }
        let response = await coreRequest(
            SupervisorHTTPRequest(
                method: "POST", target: "/api/hassio_auth", range: nil, body: body,
                contentType: "application/json"
            ))
        if response.status == 200 {
            let groupIDs = Self.extractGroupIDs(from: response)
            updateCache(username: username, password: password, groupIDs: groupIDs)
            return .authenticated(groupIDs)
        }
        if response.status == 401 || response.status == 403 || response.status == 404 {
            dismatchCache(username: username, password: password)
            return .unauthorized
        }
        return .failed
    }

    private func resetPassword(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil,
            let raw = try? JSONSerialization.jsonObject(with: request.body),
            let object = raw as? [String: Any],
            Set(object.keys) == ["username", "password"],
            let username = object["username"] as? String,
            let password = object["password"] as? String
        else {
            return .error(400, "Invalid password reset request")
        }
        guard
            let body = try? JSONSerialization.data(withJSONObject: [
                "username": username,
                "password": password,
            ])
        else {
            return .error(500, "Unable to encode password reset request")
        }
        let response = await coreRequest(
            SupervisorHTTPRequest(
                method: "POST", target: "/api/hassio_auth/password_reset", range: nil, body: body,
                contentType: "application/json"
            ))
        guard response.status == 200 else {
            if (500...599).contains(response.status) {
                return .error(502, "Unable to reset password on Home Assistant")
            }
            return .error(400, "Unable to reset password for user")
        }
        let usernameHash = Self.rehash(username)
        if cache.removeValue(forKey: usernameHash) != nil {
            saveCache()
        }
        return Self.success([:])
    }

    private func clearCache(_ request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard request.method == "DELETE" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil else {
            return .error(400, "Invalid auth cache request")
        }
        cache.removeAll()
        saveCache()
        return Self.success([:])
    }

    private func handleListUsers(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.range == nil, request.body.isEmpty || emptyObject, request.upload == nil else {
            return .error(400, "Invalid auth list request")
        }
        do {
            let users = try await listUsers().filter { !$0.username.isEmpty }
            return Self.success(["users": users.map(\.json)])
        } catch {
            UnifiedLogging.supervisor.error(
                "unable to list Home Assistant users: \(error.localizedDescription, privacy: .public)")
            return .error(502, "Unable to list Home Assistant users")
        }
    }

    private func checkCache(username: String, password: String) -> [String]? {
        let usernameHash = Self.rehash(username)
        let passwordHash = Self.rehash(password, salt: username)
        guard let entry = cache[usernameHash], entry.password == passwordHash else { return nil }
        return entry.groupIDs
    }

    private func updateCache(username: String, password: String, groupIDs: [String]) {
        let usernameHash = Self.rehash(username)
        let passwordHash = Self.rehash(password, salt: username)
        let next = CacheEntry(password: passwordHash, groupIDs: groupIDs)
        guard cache[usernameHash] != next else { return }
        cache[usernameHash] = next
        saveCache()
    }

    private func dismatchCache(username: String, password: String) {
        let usernameHash = Self.rehash(username)
        let passwordHash = Self.rehash(password, salt: username)
        guard let entry = cache[usernameHash], entry.password == passwordHash else { return }
        cache.removeValue(forKey: usernameHash)
        saveCache()
    }

    private func saveCache() {
        guard let directory else { return }
        do {
            let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard root >= 0 else { return }
            defer { close(root) }
            var info = stat()
            guard fstat(root, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { return }
            let encoded = try JSONEncoder().encode(cache)
            let temporary = ".\(Self.cacheFileName)-\(UUID().uuidString.lowercased()).tmp"
            let fd = openat(root, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            do {
                try encoded.withUnsafeBytes { bytes in
                    var offset = 0
                    while offset < bytes.count {
                        let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                        if count < 0 && errno == EINTR { continue }
                        guard count > 0 else { throw POSIXError(.EIO) }
                        offset += count
                    }
                }
                guard fcntl(fd, F_FULLFSYNC) == 0 else { throw POSIXError(.EIO) }
            } catch {
                close(fd)
                unlinkat(root, temporary, 0)
                return
            }
            close(fd)
            if renameat(root, temporary, root, Self.cacheFileName) != 0 {
                unlinkat(root, temporary, 0)
            } else {
                _ = fsync(root)
            }
        } catch {
            UnifiedLogging.supervisor.error("unable to persist Supervisor auth cache")
        }
    }

    private static func loadCache(directory: URL) -> [String: CacheEntry]? {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return nil }
        defer { close(root) }
        var dirInfo = stat()
        guard fstat(root, &dirInfo) == 0, dirInfo.st_uid == getuid(), dirInfo.st_mode & 0o077 == 0 else {
            return nil
        }
        let fd = openat(root, cacheFileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(), info.st_mode & 0o077 == 0,
            info.st_nlink == 1, info.st_size > 0, info.st_size <= 1_048_576
        else {
            return nil
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 1_048_576 else { return nil }
        }
        return try? JSONDecoder().decode([String: CacheEntry].self, from: data)
    }

    private static func rehash(_ value: String, salt: String = "") -> String {
        var current = value
        for index in 1..<20 {
            let digest = SHA256.hash(data: Data("\(current)\(index)\(salt)".utf8))
            current = digest.map { String(format: "%02x", $0) }.joined()
        }
        return current
    }

    private static func extractGroupIDs(from response: SupervisorHTTPResponse) -> [String] {
        guard case .data(let data) = response.body, !data.isEmpty,
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let groups = object["group_ids"] as? [Any]
        else {
            return []
        }
        return groups.compactMap { $0 as? String }
    }

    private static func parseFormURLEncoded(_ body: Data) -> [String: String]? {
        guard let text = String(data: body, encoding: .utf8) else { return nil }
        var values: [String: String] = [:]
        if text.isEmpty { return values }
        for pair in text.split(separator: "&", omittingEmptySubsequences: false) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let rawKey = String(parts[0]).replacingOccurrences(of: "+", with: " ")
            let rawValue = String(parts[1]).replacingOccurrences(of: "+", with: " ")
            guard let key = rawKey.removingPercentEncoding,
                let value = rawValue.removingPercentEncoding
            else { return nil }
            values[key] = value
        }
        return values
    }

    private static func success(_ data: [String: Any]) -> SupervisorHTTPResponse {
        do {
            let body = try JSONSerialization.data(withJSONObject: ["result": "ok", "data": data])
            return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
        } catch {
            return .error(500, "Unable to encode Supervisor auth response")
        }
    }

    private static func unauthorized(includeRealm: Bool) -> SupervisorHTTPResponse {
        errorResponse(401, "Unauthorized", headers: includeRealm ? realmHeaders : [:])
    }

    private static func errorResponse(
        _ status: Int, _ message: String,
        headers: [String: String] = [:]
    ) -> SupervisorHTTPResponse {
        let body =
            (try? JSONSerialization.data(withJSONObject: ["result": "error", "message": message]))
            ?? Data(#"{"result":"error","message":"Supervisor error"}"#.utf8)
        return SupervisorHTTPResponse(status: status, contentType: "application/json", body: body, headers: headers)
    }
}
