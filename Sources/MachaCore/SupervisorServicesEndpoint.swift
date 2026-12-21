import CoreFoundation
import Darwin
import Foundation

actor SupervisorServicesEndpoint {
    static let supportedServices: [String] = ["mqtt", "mysql"]
    static let allowedMQTTProtocols: Set<String> = ["3.1", "3.1.1", "5"]

    struct MQTTConfiguration: Codable, Equatable, Sendable {
        let addon: String
        let host: String
        let port: Int
        let ssl: Bool
        let `protocol`: String
        let username: String?
        let password: String?

        func json(version: SupervisorAPIVersion = .v1) -> [String: Any] {
            var result: [String: Any] = [
                version == .v2 ? "app" : "addon": addon,
                "host": host,
                "port": port,
                "ssl": ssl,
                "protocol": `protocol`,
            ]
            if let username { result["username"] = username }
            if let password { result["password"] = password }
            return result
        }
    }

    struct MySQLConfiguration: Codable, Equatable, Sendable {
        let addon: String
        let host: String
        let port: Int
        let username: String
        let password: String

        func json(version: SupervisorAPIVersion = .v1) -> [String: Any] {
            [
                version == .v2 ? "app" : "addon": addon,
                "host": host,
                "port": port,
                "username": username,
                "password": password,
            ]
        }
    }

    private struct StoredServices: Codable, Equatable, Sendable {
        var mqtt: MQTTConfiguration?
        var mysql: MySQLConfiguration?
    }

    private let storageDirectory: URL?
    private let installedApps: @Sendable () async throws -> [SupervisorAppRecord]
    private var stored: StoredServices

    init(
        directory: URL? = nil,
        installedApps: @escaping @Sendable () async throws -> [SupervisorAppRecord] = { [] }
    ) {
        self.storageDirectory = directory
        self.installedApps = installedApps
        self.stored = directory.flatMap(Self.loadStored) ?? StoredServices()
    }

    func response(
        to request: SupervisorHTTPRequest, appSlug: String? = nil,
        version: SupervisorAPIVersion = .v1
    ) async -> SupervisorHTTPResponse {
        guard request.range == nil, request.upload == nil,
            let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil, url.query == nil,
            url.fragment == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid services request")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, parts[0] == "services" else {
            return .error(404, "Not Found")
        }
        if parts.count == 1 {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid services request") }
            return await listServices()
        }
        guard parts.count == 2 else { return .error(404, "Not Found") }
        let service = parts[1]
        guard Self.supportedServices.contains(service) else {
            return .error(404, "Service not found")
        }
        switch request.method {
        case "GET":
            guard validEmptyBody(request.body) else { return .error(400, "Invalid services request") }
            return await getService(service, appSlug: appSlug, version: version)
        case "POST":
            return await setService(service, request: request, appSlug: appSlug)
        case "DELETE":
            guard validEmptyBody(request.body) else { return .error(400, "Invalid services request") }
            return await deleteService(service, appSlug: appSlug)
        default:
            return .error(405, "Method not allowed")
        }
    }

    func removeServices(forApp slug: String) {
        var changed = false
        if stored.mqtt?.addon == slug {
            stored.mqtt = nil
            changed = true
        }
        if stored.mysql?.addon == slug {
            stored.mysql = nil
            changed = true
        }
        if changed { persist() }
    }

    private func listServices() async -> SupervisorHTTPResponse {
        let apps: [SupervisorAppRecord]
        do {
            apps = try await installedApps()
        } catch {
            return .error(500, "Unable to load installed apps")
        }
        let items: [[String: Any]] = Self.supportedServices.map { slug in
            let providers =
                apps
                .filter { $0.declaredServices.contains(.init(service: slug, role: .provide)) }
                .map(\.slug)
                .sorted()
            return [
                "slug": slug,
                "available": isAvailable(slug),
                "providers": providers,
            ]
        }
        return json(["result": "ok", "data": ["services": items]])
    }

    private func getService(
        _ service: String, appSlug: String?,
        version: SupervisorAPIVersion
    ) async -> SupervisorHTTPResponse {
        if let appSlug {
            guard await appHasAccess(appSlug, to: service, requireProvide: false) else {
                return .error(403, "No access to service \(service)")
            }
        }
        switch service {
        case "mqtt":
            guard let config = stored.mqtt else { return .error(400, "Service not enabled") }
            return json(["result": "ok", "data": config.json(version: version)])
        case "mysql":
            guard let config = stored.mysql else { return .error(400, "Service not enabled") }
            return json(["result": "ok", "data": config.json(version: version)])
        default:
            return .error(404, "Service not found")
        }
    }

    private func setService(
        _ service: String, request: SupervisorHTTPRequest,
        appSlug: String?
    ) async -> SupervisorHTTPResponse {
        guard let appSlug else {
            return .error(403, "Only apps can set service data")
        }
        guard await appHasAccess(appSlug, to: service, requireProvide: true) else {
            return .error(403, "No provide access to service \(service)")
        }
        guard !request.body.isEmpty,
            let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
        else {
            return .error(400, "Invalid service configuration")
        }
        switch service {
        case "mqtt":
            guard let config = Self.parseMQTT(body, addon: appSlug) else {
                return .error(400, "Invalid mqtt service configuration")
            }
            stored.mqtt = config
            persist()
            return json(["result": "ok", "data": [:] as [String: Any]])
        case "mysql":
            guard let config = Self.parseMySQL(body, addon: appSlug) else {
                return .error(400, "Invalid mysql service configuration")
            }
            stored.mysql = config
            persist()
            return json(["result": "ok", "data": [:] as [String: Any]])
        default:
            return .error(404, "Service not found")
        }
    }

    private func deleteService(_ service: String, appSlug: String?) async -> SupervisorHTTPResponse {
        guard let appSlug else {
            return .error(403, "Only apps can delete service data")
        }
        guard await appHasAccess(appSlug, to: service, requireProvide: true) else {
            return .error(403, "No provide access to service \(service)")
        }
        switch service {
        case "mqtt":
            if let current = stored.mqtt, current.addon != appSlug {
                return .error(403, "Only the providing app can delete service data")
            }
            stored.mqtt = nil
            persist()
            return json(["result": "ok", "data": [:] as [String: Any]])
        case "mysql":
            if let current = stored.mysql, current.addon != appSlug {
                return .error(403, "Only the providing app can delete service data")
            }
            stored.mysql = nil
            persist()
            return json(["result": "ok", "data": [:] as [String: Any]])
        default:
            return .error(404, "Service not found")
        }
    }

    private func isAvailable(_ service: String) -> Bool {
        switch service {
        case "mqtt": stored.mqtt != nil
        case "mysql": stored.mysql != nil
        default: false
        }
    }

    private func appHasAccess(_ slug: String, to service: String, requireProvide: Bool) async -> Bool {
        guard let apps = try? await installedApps(),
            let record = apps.first(where: { $0.slug == slug })
        else {
            return false
        }
        if requireProvide {
            return record.declaredServices.contains(.init(service: service, role: .provide))
        }
        return record.declaredServices.contains(where: { $0.service == service })
    }

    private static func parseMQTT(_ body: [String: Any], addon: String) -> MQTTConfiguration? {
        let allowedKeys: Set<String> = ["host", "port", "ssl", "protocol", "username", "password"]
        guard Set(body.keys).isSubset(of: allowedKeys),
            let host = body["host"] as? String, !host.isEmpty,
            let port = parsePort(body["port"])
        else {
            return nil
        }
        let ssl: Bool
        if let rawSSL = body["ssl"] {
            guard let number = rawSSL as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return nil
            }
            ssl = number.boolValue
        } else {
            ssl = false
        }
        let proto: String
        if let rawProto = body["protocol"] {
            guard let value = rawProto as? String, allowedMQTTProtocols.contains(value) else {
                return nil
            }
            proto = value
        } else {
            proto = "3.1.1"
        }
        let username: String?
        if let rawUser = body["username"] {
            guard let value = rawUser as? String else { return nil }
            username = value
        } else {
            username = nil
        }
        let password: String?
        if let rawPass = body["password"] {
            guard let value = rawPass as? String else { return nil }
            password = value
        } else {
            password = nil
        }
        return MQTTConfiguration(
            addon: addon, host: host, port: port, ssl: ssl,
            protocol: proto, username: username, password: password)
    }

    private static func parseMySQL(_ body: [String: Any], addon: String) -> MySQLConfiguration? {
        let allowedKeys: Set<String> = ["host", "port", "username", "password"]
        guard Set(body.keys).isSubset(of: allowedKeys),
            let host = body["host"] as? String, !host.isEmpty,
            let port = parsePort(body["port"]),
            let username = body["username"] as? String,
            let password = body["password"] as? String
        else {
            return nil
        }
        return MySQLConfiguration(addon: addon, host: host, port: port, username: username, password: password)
    }

    private static func parsePort(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.doubleValue.rounded(.towardZero) == number.doubleValue
        else {
            return nil
        }
        let port = number.intValue
        guard (1...65535).contains(port) else { return nil }
        return port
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
            let data = try JSONEncoder().encode(stored)
            try Self.savePrivateFile(data, named: "services.json", in: directory)
        } catch {
            UnifiedLogging.supervisor.error("unable to save services state")
        }
    }

    private static func loadStored(in directory: URL) -> StoredServices? {
        guard let data = readPrivateFile(named: "services.json", in: directory) else { return nil }
        return try? JSONDecoder().decode(StoredServices.self, from: data)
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
