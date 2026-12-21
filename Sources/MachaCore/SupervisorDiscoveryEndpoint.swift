import Darwin
import Foundation

actor SupervisorDiscoveryEndpoint {
    struct Message: Codable, Equatable, Sendable {
        let uuid: String
        let addon: String
        let service: String
        var configData: Data

        func json(version: SupervisorAPIVersion = .v1) -> [String: Any] {
            let config = (try? JSONSerialization.jsonObject(with: configData) as? [String: Any]) ?? [:]
            return [
                version == .v2 ? "app" : "addon": addon,
                "service": service,
                "uuid": uuid,
                "config": config,
            ]
        }
    }

    private let storageDirectory: URL?
    private let installedApps: @Sendable () async throws -> [SupervisorAppRecord]
    private let coreRequest: (@Sendable (SupervisorHTTPRequest) async -> SupervisorHTTPResponse)?
    private var messages: [String: Message]

    init(
        directory: URL? = nil,
        installedApps: @escaping @Sendable () async throws -> [SupervisorAppRecord] = { [] },
        coreRequest: (@Sendable (SupervisorHTTPRequest) async -> SupervisorHTTPResponse)? = nil
    ) {
        self.storageDirectory = directory
        self.installedApps = installedApps
        self.coreRequest = coreRequest
        let loaded = directory.flatMap(Self.loadStored) ?? []
        var map: [String: Message] = [:]
        for message in loaded {
            map[message.uuid] = message
        }
        self.messages = map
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
            return .error(400, "Invalid discovery request")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, parts[0] == "discovery" else {
            return .error(404, "Not Found")
        }
        if parts.count == 1 {
            switch request.method {
            case "GET":
                guard validEmptyBody(request.body) else { return .error(400, "Invalid discovery request") }
                return await listDiscovery(version: version)
            case "POST":
                return await sendDiscovery(request: request, appSlug: appSlug)
            default:
                return .error(405, "Method not allowed")
            }
        }
        guard parts.count == 2 else { return .error(404, "Not Found") }
        let uuid = parts[1]
        switch request.method {
        case "GET":
            guard validEmptyBody(request.body) else { return .error(400, "Invalid discovery request") }
            return getDiscovery(uuid: uuid, version: version)
        case "DELETE":
            guard validEmptyBody(request.body) else { return .error(400, "Invalid discovery request") }
            return await deleteDiscovery(uuid: uuid, appSlug: appSlug)
        default:
            return .error(405, "Method not allowed")
        }
    }

    func removeMessages(forApp slug: String) async {
        let removed = messages.values.filter { $0.addon == slug }
        guard !removed.isEmpty else { return }
        for message in removed {
            messages.removeValue(forKey: message.uuid)
        }
        persist()
        for message in removed {
            await pushToCore(message, method: "DELETE")
        }
    }

    private func listDiscovery(version: SupervisorAPIVersion) async -> SupervisorHTTPResponse {
        let apps: [SupervisorAppRecord]
        do {
            apps = try await installedApps()
        } catch {
            return .error(500, "Unable to load installed apps")
        }
        let runningSlugs = Set(apps.filter { $0.state == .running }.map(\.slug))
        let visibleMessages = messages.values
            .filter { runningSlugs.contains($0.addon) }
            .sorted { ($0.addon, $0.service, $0.uuid) < ($1.addon, $1.service, $1.uuid) }
            .map { $0.json(version: version) }

        var servicesMap: [String: [String]] = [:]
        for app in apps {
            for service in app.declaredDiscovery {
                servicesMap[service, default: []].append(app.slug)
            }
        }
        for key in servicesMap.keys {
            servicesMap[key]?.sort()
        }

        return json([
            "result": "ok",
            "data": [
                "discovery": visibleMessages,
                "services": servicesMap,
            ],
        ])
    }

    private func sendDiscovery(request: SupervisorHTTPRequest, appSlug: String?) async -> SupervisorHTTPResponse {
        guard let appSlug else {
            return .error(403, "Only apps can send discovery messages")
        }
        guard !request.body.isEmpty,
            let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
            Set(body.keys).isSubset(of: ["service", "config"]),
            let service = body["service"] as? String, !service.isEmpty
        else {
            return .error(400, "Invalid discovery payload")
        }
        let configObj: [String: Any]
        if let rawConfig = body["config"] {
            if rawConfig is NSNull {
                configObj = [:]
            } else if let dict = rawConfig as? [String: Any] {
                configObj = dict
            } else {
                return .error(400, "Invalid discovery config")
            }
        } else {
            configObj = [:]
        }
        guard let apps = try? await installedApps(),
            let record = apps.first(where: { $0.slug == appSlug }),
            record.declaredDiscovery.contains(service)
        else {
            return .error(403, "App does not have access to discovery service \(service)")
        }
        guard JSONSerialization.isValidJSONObject(configObj),
            let configData = try? JSONSerialization.data(withJSONObject: configObj, options: [.sortedKeys])
        else {
            return .error(400, "Invalid discovery config")
        }

        let message: Message
        if var existing = messages.values.first(where: { $0.addon == appSlug && $0.service == service }) {
            if existing.configData == configData {
                return json(["result": "ok", "data": ["uuid": existing.uuid]])
            }
            existing.configData = configData
            messages[existing.uuid] = existing
            message = existing
        } else {
            let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let created = Message(uuid: uuid, addon: appSlug, service: service, configData: configData)
            messages[uuid] = created
            message = created
        }

        persist()
        await pushToCore(message, method: "POST")
        return json(["result": "ok", "data": ["uuid": message.uuid]])
    }

    private func getDiscovery(uuid: String, version: SupervisorAPIVersion) -> SupervisorHTTPResponse {
        guard let message = messages[uuid] else {
            return .error(404, "Discovery message not found")
        }
        return json(["result": "ok", "data": message.json(version: version)])
    }

    private func deleteDiscovery(uuid: String, appSlug: String?) async -> SupervisorHTTPResponse {
        guard let message = messages[uuid] else {
            return .error(404, "Discovery message not found")
        }
        if let appSlug, message.addon != appSlug {
            return .error(403, "Only the owning app can delete this discovery message")
        }
        messages.removeValue(forKey: uuid)
        persist()
        await pushToCore(message, method: "DELETE")
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func pushToCore(_ message: Message, method: String) async {
        guard let coreRequest else { return }
        let payload: [String: Any] = [
            "addon": message.addon,
            "service": message.service,
            "uuid": message.uuid,
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return
        }
        let req = SupervisorHTTPRequest(
            method: method,
            target: "/api/hassio_push/discovery/\(message.uuid)",
            range: nil,
            body: body,
            contentType: "application/json"
        )
        _ = await coreRequest(req)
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
            let sorted = messages.values.sorted { $0.uuid < $1.uuid }
            let data = try JSONEncoder().encode(sorted)
            try Self.savePrivateFile(data, named: "discovery.json", in: directory)
        } catch {
            UnifiedLogging.supervisor.error("unable to save discovery state")
        }
    }

    private static func loadStored(in directory: URL) -> [Message]? {
        guard let data = readPrivateFile(named: "discovery.json", in: directory) else { return nil }
        return try? JSONDecoder().decode([Message].self, from: data)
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
