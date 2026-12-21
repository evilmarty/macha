import CoreFoundation
import CoreServices
import Darwin
import Foundation

enum HostPowerAction: String, Sendable {
    case reboot
    case shutdown
}

enum HostPowerError: LocalizedError, Sendable {
    case appleEventFailed(HostPowerAction, OSStatus)

    var errorDescription: String? {
        switch self {
        case .appleEventFailed(let action, let status):
            "macOS rejected the host \(action.rawValue) request (OSStatus \(status))."
        }
    }
}

private actor PowerActionGate {
    private var inProgress = false

    func begin() -> Bool {
        guard !inProgress else { return false }
        inProgress = true
        return true
    }

    func finish() {
        inProgress = false
    }
}

struct SupervisorHostEndpoint: Sendable {
    static let defaultIdentifier = "macha"

    private let logs: SupervisorLogEndpoint
    private let directory: URL?
    private let sharedFolderOrigins: (@Sendable () async -> SharedFolderOrigins)?
    private let mounts: SupervisorMountsEndpoint?
    private let discoverDisks: @Sendable () -> [HostDisk]
    private let claimedDiskUUIDs: @Sendable () async -> Set<String>
    private let readVolumeUsage: @Sendable (URL) throws -> SupervisorDiskUsage.VolumeUsage
    private let bootID: @Sendable () -> String
    private let hostname: @Sendable () -> String
    private let isPowerControlEnabled: @Sendable () async -> Bool
    private let performPowerAction: (@Sendable (HostPowerAction) async throws -> Void)?
    private let powerGate = PowerActionGate()

    init(
        logs: SupervisorLogEndpoint,
        directory: URL? = nil,
        sharedFolderOrigins: (@Sendable () async -> SharedFolderOrigins)? = nil,
        mounts: SupervisorMountsEndpoint? = nil,
        discoverDisks: @escaping @Sendable () -> [HostDisk] = MacOSExternalDiskDiscovery.discover,
        claimedDiskUUIDs: @escaping @Sendable () async -> Set<String> = { [] },
        readVolumeUsage: @escaping @Sendable (URL) throws -> SupervisorDiskUsage.VolumeUsage = SupervisorDiskUsage
            .readVolumeUsage,
        bootID: @escaping @Sendable () -> String = SupervisorHostEndpoint.currentBootID,
        hostname: @escaping @Sendable () -> String = { Host.current().localizedName ?? "macha" },
        isPowerControlEnabled: @escaping @Sendable () async -> Bool = { false },
        performPowerAction: (@Sendable (HostPowerAction) async throws -> Void)? = nil
    ) {
        self.logs = logs
        self.directory = directory
        self.sharedFolderOrigins = sharedFolderOrigins
        self.mounts = mounts
        self.discoverDisks = discoverDisks
        self.claimedDiskUUIDs = claimedDiskUUIDs
        self.readVolumeUsage = readVolumeUsage
        self.bootID = bootID
        self.hostname = hostname
        self.isPowerControlEnabled = isPowerControlEnabled
        self.performPowerAction = performPowerAction
    }

    static func sendLoginWindowPowerEvent(_ action: HostPowerAction) throws {
        let bundleID = "com.apple.loginwindow"
        var target = AEAddressDesc()
        let targetStatus = bundleID.utf8CString.withUnsafeBufferPointer { buffer in
            AECreateDesc(
                DescType(typeApplicationBundleID),
                buffer.baseAddress,
                max(0, buffer.count - 1),
                &target
            )
        }
        guard targetStatus == noErr else {
            throw HostPowerError.appleEventFailed(action, OSStatus(targetStatus))
        }
        defer { AEDisposeDesc(&target) }

        let eventID: AEEventID =
            switch action {
            case .reboot: AEEventID(kAERestart)
            case .shutdown: AEEventID(kAEShutDown)
            }
        var event = AppleEvent()
        let createStatus = AECreateAppleEvent(
            AEEventClass(kCoreEventClass),
            eventID,
            &target,
            AEReturnID(kAutoGenerateReturnID),
            AETransactionID(kAnyTransactionID),
            &event
        )
        guard createStatus == noErr else {
            throw HostPowerError.appleEventFailed(action, OSStatus(createStatus))
        }
        defer { AEDisposeDesc(&event) }

        var reply = AppleEvent()
        let sendStatus = AESendMessage(
            &event,
            &reply,
            AESendMode(kAENoReply),
            Int(kAEDefaultTimeout)
        )
        if sendStatus != noErr {
            throw HostPowerError.appleEventFailed(action, sendStatus)
        }
        AEDisposeDesc(&reply)
    }

    static func currentBootID() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else {
            return fallbackBootID
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else {
            return fallbackBootID
        }
        let raw = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let normalized = raw.replacingOccurrences(of: "-", with: "").lowercased()
        return normalized.isEmpty ? fallbackBootID : normalized
    }

    private static let fallbackBootID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) async
        -> SupervisorHTTPResponse
    {
        guard request.upload == nil,
            let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil,
            url.fragment == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid host request")
        }
        let path = url.path
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, parts[0] == "host" else {
            return .error(404, "Not Found")
        }

        if parts.count >= 2, parts[1] == "logs" {
            return handleLogs(parts: parts, request: request, hasQuery: url.query != nil)
        }

        if parts.count == 4, parts[1] == "disks", parts[3] == "usage" {
            return await handleDiskUsage(disk: parts[2], queryItems: url.queryItems, request: request, version: version)
        }

        guard request.range == nil, url.query == nil else {
            return .error(400, "Invalid host request")
        }

        switch parts {
        case ["host", "options"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return handleOptions(request)
        case ["host", "reload"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid host reload request") }
            return json(["result": "ok", "data": [:] as [String: Any]])
        case ["host", "reboot"]:
            return await handlePowerAction(.reboot, request: request)
        case ["host", "shutdown"]:
            return await handlePowerAction(.shutdown, request: request)
        case ["host", "services"]:
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid host services request") }
            return json(["result": "ok", "data": ["services": [[String: Any]]()]])
        case ["host", "disks"]:
            return await handleDisks(request)
        default:
            if parts.count >= 2, parts[1] == "services" {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                return .error(400, "Host service control is not supported on macOS")
            }
            if parts.count >= 2, parts[1] == "disks" {
                return .error(400, "Host disk management is not supported on macOS")
            }
            return .error(404, "Not Found")
        }
    }

    private func handleLogs(parts: [String], request: SupervisorHTTPRequest, hasQuery: Bool) -> SupervisorHTTPResponse {
        // /host/logs, /host/logs/latest, /host/logs/follow
        if parts == ["host", "logs"] || parts == ["host", "logs", "latest"] || parts == ["host", "logs", "follow"] {
            return logs.response(to: request, logPath: "/host/logs")
        }

        // /host/logs/boots
        if parts == ["host", "logs", "boots"] {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard request.range == nil, !hasQuery, validEmptyBody(request.body) else {
                return .error(400, "Invalid host logs request")
            }
            return json(["result": "ok", "data": ["boots": ["0": bootID()]]])
        }

        // /host/logs/identifiers
        if parts == ["host", "logs", "identifiers"] {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard request.range == nil, !hasQuery, validEmptyBody(request.body) else {
                return .error(400, "Invalid host logs request")
            }
            return json(["result": "ok", "data": ["identifiers": [Self.defaultIdentifier]]])
        }

        // /host/logs/identifiers/{id}[/latest|/follow]
        if parts.count >= 4, parts[2] == "identifiers",
            parts.count == 4 || (parts.count == 5 && (parts[4] == "latest" || parts[4] == "follow"))
        {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            let identifier = parts[3]
            guard identifier == Self.defaultIdentifier else {
                return .error(404, "Log identifier not found")
            }
            return logs.response(to: request, logPath: "/host/logs/identifiers/\(identifier)")
        }

        // /host/logs/boots/{boot}[/latest|/follow]
        if parts.count >= 4, parts[2] == "boots",
            parts.count == 4 || (parts.count == 5 && (parts[4] == "latest" || parts[4] == "follow"))
        {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            let boot = parts[3]
            guard boot == "0" || boot == bootID() else {
                return .error(400, "Boot ID not found")
            }
            return logs.response(to: request, logPath: "/host/logs/boots/\(boot)")
        }

        // /host/logs/boots/{boot}/identifiers/{id}[/latest|/follow]
        if parts.count >= 6, parts[2] == "boots", parts[4] == "identifiers",
            parts.count == 6 || (parts.count == 7 && (parts[6] == "latest" || parts[6] == "follow"))
        {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            let boot = parts[3]
            guard boot == "0" || boot == bootID() else {
                return .error(400, "Boot ID not found")
            }
            let identifier = parts[5]
            guard identifier == Self.defaultIdentifier else {
                return .error(404, "Log identifier not found")
            }
            return logs.response(to: request, logPath: "/host/logs/boots/\(boot)/identifiers/\(identifier)")
        }

        return .error(404, "Not Found")
    }

    private func handleOptions(_ request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard !request.body.isEmpty,
            let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
            Set(body.keys).isSubset(of: ["hostname"])
        else {
            return .error(400, "Unsupported host options")
        }
        if let rawHostname = body["hostname"] {
            guard let requested = rawHostname as? String, !requested.isEmpty else {
                return .error(400, "Invalid hostname")
            }
            guard requested == hostname() else {
                return .error(400, "Changing the macOS host hostname is not supported in macHA")
            }
        }
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func handlePowerAction(_ action: HostPowerAction, request: SupervisorHTTPRequest) async
        -> SupervisorHTTPResponse
    {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard validPowerActionBody(request.body) else {
            return .error(400, "Invalid host \(action.rawValue) request")
        }
        guard await isPowerControlEnabled(), let performPowerAction else {
            return .error(400, "Host \(action.rawValue) is disabled in macHA Preferences")
        }
        guard await powerGate.begin() else {
            return .error(400, "A host power action is already in progress")
        }
        let gate = powerGate
        Task {
            do {
                try await performPowerAction(action)
            } catch {
                await gate.finish()
                UnifiedLogging.supervisor.error(
                    "host \(action.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func handleDisks(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        guard validEmptyBody(request.body) else { return .error(400, "Invalid host disks request") }
        let claimed = await claimedDiskUUIDs()
        let disks = discoverDisks().compactMap { $0.excludingClaimed(uuids: claimed) }
        return json([
            "result": "ok",
            "data": [
                "disks": disks.map(\.jsonRepresentation)
            ],
        ])
    }

    private func handleDiskUsage(
        disk: String,
        queryItems: [URLQueryItem]?,
        request: SupervisorHTTPRequest,
        version: SupervisorAPIVersion
    ) async -> SupervisorHTTPResponse {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        guard request.range == nil, validEmptyBody(request.body) else {
            return .error(400, "Invalid disk usage request")
        }

        if disk == "default" {
            guard let maxDepth = parseMaxDepth(queryItems, defaultValue: 1, minimum: 1) else {
                return .error(400, "Invalid max_depth parameter")
            }
            return await defaultDiskUsage(maxDepth: maxDepth, version: version)
        }

        guard let maxDepth = parseMaxDepth(queryItems, defaultValue: 0, minimum: 0) else {
            return .error(400, "Invalid max_depth parameter")
        }
        return await mountDiskUsage(name: disk, maxDepth: maxDepth)
    }

    private func defaultDiskUsage(maxDepth: Int, version: SupervisorAPIVersion) async -> SupervisorHTTPResponse {
        guard let directory else {
            return .error(503, "Disk usage is not available")
        }
        let origins = await sharedFolderOrigins?() ?? .default
        let dataID = version == .v2 ? "apps_data" : "addons_data"
        let configID = version == .v2 ? "apps_config" : "addons_config"
        let knownPaths: [(id: String, url: URL)] = [
            (dataID, directory.appendingPathComponent("apps/data", isDirectory: true)),
            (
                configID,
                origins.customURL(for: .appConfigs)
                    ?? directory.appendingPathComponent("app_configs", isDirectory: true)
            ),
            ("media", origins.customURL(for: .media) ?? directory.appendingPathComponent("media", isDirectory: true)),
            ("share", origins.customURL(for: .share) ?? directory.appendingPathComponent("share", isDirectory: true)),
            (
                "backup",
                origins.customURL(for: .backup) ?? directory.appendingPathComponent("backups/local", isDirectory: true)
            ),
            ("ssl", origins.customURL(for: .ssl) ?? directory.appendingPathComponent("ssl", isDirectory: true)),
            ("homeassistant", directory.appendingPathComponent("config", isDirectory: true)),
        ]
        let volumeReader = readVolumeUsage
        let result: Result<(SupervisorDiskUsage.VolumeUsage, [SupervisorDiskUsage.DirectoryEntry], Int64), Error> =
            await Task.detached(priority: .utility) {
                do {
                    let volume = try volumeReader(directory)
                    let rootDevice = SupervisorDiskUsage.deviceID(of: directory)
                    var entries: [SupervisorDiskUsage.DirectoryEntry] = []
                    var sameDeviceKnownBytes: Int64 = 0
                    for (id, url) in knownPaths {
                        let measured = SupervisorDiskUsage.directoryStructure(at: url, maxDepth: maxDepth)
                        entries.append(
                            SupervisorDiskUsage.DirectoryEntry(
                                id: id,
                                label: id,
                                usedBytes: measured.usedBytes,
                                children: measured.children
                            )
                        )
                        if let rootDevice, SupervisorDiskUsage.deviceID(of: url) == rootDevice {
                            sameDeviceKnownBytes += measured.usedBytes
                        }
                    }
                    let systemBytes = max(0, volume.usedBytes - sameDeviceKnownBytes)
                    return .success((volume, entries, systemBytes))
                } catch {
                    return .failure(error)
                }
            }.value

        switch result {
        case .failure:
            return .error(500, "Could not read disk usage")
        case .success(let (volume, entries, systemBytes)):
            let systemEntry = SupervisorDiskUsage.DirectoryEntry(
                id: "system",
                label: "System",
                usedBytes: systemBytes
            )
            let data: [String: Any] = [
                "id": "root",
                "label": "Root",
                "total_bytes": volume.totalBytes,
                "used_bytes": volume.usedBytes,
                "children": ([systemEntry] + entries).map { $0.json() },
            ]
            return json(["result": "ok", "data": data])
        }
    }

    private func mountDiskUsage(name: String, maxDepth: Int) async -> SupervisorHTTPResponse {
        guard let mounts, let status = await mounts.mountStatus(named: name) else {
            return .error(404, "Mount \(name) not found")
        }
        guard status.mounted else {
            return .error(400, "Mount \(name) is not mounted")
        }
        let mountURL = status.url
        let volumeReader = readVolumeUsage
        let result: Result<(SupervisorDiskUsage.VolumeUsage, [SupervisorDiskUsage.DirectoryEntry]?), Error> =
            await Task.detached(priority: .utility) {
                do {
                    let volume = try volumeReader(mountURL)
                    guard maxDepth >= 2 else {
                        return .success((volume, nil))
                    }
                    let measured = SupervisorDiskUsage.directoryStructure(at: mountURL, maxDepth: maxDepth)
                    let folderSum = measured.children.reduce(Int64(0)) { $0 + $1.usedBytes }
                    guard folderSum <= volume.usedBytes else {
                        return .success((volume, nil))
                    }
                    var children = measured.children
                    let otherBytes = volume.usedBytes - folderSum
                    if otherBytes > 0 {
                        children.append(
                            SupervisorDiskUsage.DirectoryEntry(
                                id: "other",
                                label: "Other",
                                usedBytes: otherBytes
                            )
                        )
                    }
                    return .success((volume, children.isEmpty ? nil : children))
                } catch {
                    return .failure(error)
                }
            }.value

        switch result {
        case .failure:
            return .error(500, "Could not read disk usage for mount \(name)")
        case .success(let (volume, children)):
            var data: [String: Any] = [
                "id": name,
                "label": name,
                "total_bytes": volume.totalBytes,
                "used_bytes": volume.usedBytes,
            ]
            if let children {
                data["children"] = children.map { $0.json() }
            }
            return json(["result": "ok", "data": data])
        }
    }

    private func parseMaxDepth(_ queryItems: [URLQueryItem]?, defaultValue: Int, minimum: Int) -> Int? {
        guard let queryItems, !queryItems.isEmpty else { return defaultValue }
        guard queryItems.count == 1,
            queryItems[0].name == "max_depth",
            let raw = queryItems[0].value,
            let parsed = Int(raw),
            parsed >= minimum
        else {
            return nil
        }
        return parsed
    }

    private func validPowerActionBody(_ body: Data) -> Bool {
        if body.isEmpty { return true }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        guard Set(object.keys).isSubset(of: ["force"]) else { return false }
        if let force = object["force"] {
            guard let number = force as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return false
            }
        }
        return true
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
}
