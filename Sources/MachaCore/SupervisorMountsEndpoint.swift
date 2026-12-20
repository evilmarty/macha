import Darwin
import Foundation

struct SupervisorMount: Codable, Equatable, Sendable {
    enum MountType: String, Codable, Sendable {
        case cifs
        case nfs
        case disk
    }

    enum Usage: String, Codable, Sendable {
        case backup
        case media
        case share
    }

    enum State: String, Codable, Sendable {
        case active
        case inactive
        case failed
        case unknown
    }

    let name: String
    let type: MountType
    let usage: Usage
    let server: String?
    let share: String?
    let path: String?
    let port: UInt16?
    let username: String?
    let password: String?
    let version: String?
    let uuid: String?
    let filesystem: String?
    let readOnly: Bool

    static let supportedCIFSVersions: Set<String> = ["2.0", "2.1", "3.0", "3.1.1"]

    var userPath: String? {
        switch usage {
        case .media: "/media/\(name)"
        case .share: "/share/\(name)"
        case .backup: nil
        }
    }

    static func validName(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 64 else { return false }
        return value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
        }
    }

    static func validServer(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 255 else { return false }
        return !value.unicodeScalars.contains { scalar in
            CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || scalar == "/" || scalar == "\\"
        }
    }

    func validate() throws {
        guard Self.validName(name) else {
            throw SupervisorMountsError.invalidMount("Invalid mount name")
        }
        if usage == .backup, readOnly {
            throw SupervisorMountsError.invalidMount("Backup mounts cannot be read-only")
        }
        switch type {
        case .cifs:
            guard let server, Self.validServer(server) else {
                throw SupervisorMountsError.invalidMount("Invalid mount name or server")
            }
            if let port, port == 0 {
                throw SupervisorMountsError.invalidMount("Invalid mount port")
            }
            guard let share, !share.isEmpty, !share.contains(".."), !share.hasPrefix("/"),
                  path == nil, uuid == nil, filesystem == nil else {
                throw SupervisorMountsError.invalidMount("CIFS mount requires a valid share")
            }
            if let version, !Self.supportedCIFSVersions.contains(version) {
                throw SupervisorMountsError.invalidMount("Unsupported CIFS version")
            }
        case .nfs:
            guard let server, Self.validServer(server) else {
                throw SupervisorMountsError.invalidMount("Invalid mount name or server")
            }
            if let port, port == 0 {
                throw SupervisorMountsError.invalidMount("Invalid mount port")
            }
            guard let path, path.hasPrefix("/"), !path.contains(".."),
                  share == nil, username == nil, password == nil, version == nil,
                  uuid == nil, filesystem == nil else {
                throw SupervisorMountsError.invalidMount("NFS mount requires an absolute path")
            }
        case .disk:
            guard let uuid, !uuid.isEmpty,
                  server == nil, share == nil, path == nil, port == nil,
                  username == nil, password == nil, version == nil else {
                throw SupervisorMountsError.invalidMount("Disk mount requires a valid volume UUID")
            }
        }
    }

    func jsonRepresentation(state: State) -> [String: Any] {
        var result: [String: Any] = [
            "name": name,
            "type": type.rawValue,
            "usage": usage.rawValue,
            "read_only": readOnly,
            "state": state.rawValue,
            "user_path": userPath.map { $0 as Any } ?? NSNull(),
        ]
        if let server { result["server"] = server }
        if let share { result["share"] = share }
        if let path { result["path"] = path }
        if let port { result["port"] = Int(port) }
        if let version { result["version"] = version }
        if let username { result["username"] = username }
        if let uuid { result["uuid"] = uuid }
        if let filesystem { result["filesystem"] = filesystem }
        return result
    }
}

enum SupervisorMountsError: LocalizedError {
    case invalidMount(String)
    case alreadyExists(String)
    case notFound(String)
    case mountFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidMount(let message): message
        case .alreadyExists(let name): "Mount \(name) already exists"
        case .notFound(let name): "Mount \(name) not found"
        case .mountFailed(let message): message
        }
    }
}

protocol SupervisorMountDriver: Sendable {
    func mount(_ mount: SupervisorMount, at mountPoint: URL) async throws
    func unmount(at mountPoint: URL) async throws
    func isMounted(at mountPoint: URL) async -> Bool
}

struct SystemSupervisorMountDriver: SupervisorMountDriver {
    func mount(_ mount: SupervisorMount, at mountPoint: URL) async throws {
        try FileManager.default.createDirectory(
            at: mountPoint, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let executable: String
        var arguments: [String] = []
        switch mount.type {
        case .cifs:
            executable = "/sbin/mount_smbfs"
            if mount.readOnly {
                arguments += ["-o", "rdonly"]
            }
            var authority = ""
            if let user = mount.username, !user.isEmpty {
                let encodedUser = user.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? user
                if let pass = mount.password {
                    let encodedPass = pass.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed) ?? pass
                    authority = "\(encodedUser):\(encodedPass)@"
                } else {
                    authority = "\(encodedUser)@"
                }
            }
            let server = mount.server ?? ""
            let hostPart = mount.port.map { "\(server):\($0)" } ?? server
            let encodedShare = (mount.share ?? "").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? (mount.share ?? "")
            arguments += ["//\(authority)\(hostPart)/\(encodedShare)", mountPoint.path]
        case .nfs:
            executable = "/sbin/mount_nfs"
            var opts: [String] = ["resvport"]
            if mount.readOnly { opts.append("rdonly") }
            if let port = mount.port { opts.append("port=\(port)") }
            arguments += ["-o", opts.joined(separator: ","), "\(mount.server ?? ""):\(mount.path ?? "/")", mountPoint.path]
        case .disk:
            return
        }
        try await runProcess(executable: executable, arguments: arguments)
    }

    func unmount(at mountPoint: URL) async throws {
        guard await isMounted(at: mountPoint) else { return }
        try await runProcess(executable: "/sbin/umount", arguments: [mountPoint.path])
    }

    func isMounted(at mountPoint: URL) async -> Bool {
        var info = statfs()
        guard statfs(mountPoint.path, &info) == 0 else { return false }
        let mountedOn = withUnsafePointer(to: info.f_mntonname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        return URL(fileURLWithPath: mountedOn).standardizedFileURL.path
            == mountPoint.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func runProcess(executable: String, arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let stderr = Pipe()
            process.standardError = stderr
            process.standardOutput = FileHandle.nullDevice
            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    let data = stderr.fileHandleForReading.readDataToEndOfFile()
                    let message = String(decoding: data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: SupervisorMountsError.mountFailed(
                        message.isEmpty ? "\(executable) exited with status \(proc.terminationStatus)" : message
                    ))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: SupervisorMountsError.mountFailed(error.localizedDescription))
            }
        }
    }
}

actor SupervisorMountsEndpoint {
    struct ActiveSharedMount: Equatable, Sendable {
        let name: String
        let usage: SupervisorMount.Usage
        let url: URL
        let readOnly: Bool
    }

    private struct PersistedState: Codable {
        let version: Int
        var defaultBackupMount: String?
        var mounts: [SupervisorMount]
    }

    private let directory: URL
    private let mountsDirectory: URL
    private let stateFile: URL
    private let sharedFolderOrigins: (@Sendable () async -> SharedFolderOrigins)?
    private let driver: any SupervisorMountDriver
    private let discoverDisks: @Sendable () -> [HostDisk]
    private var onSharedMountChange: (@Sendable (Set<SupervisorMount.Usage>) async -> Void)?
    private var mounts: [String: SupervisorMount] = [:]
    private var states: [String: SupervisorMount.State] = [:]
    private var defaultBackupMount: String?

    init(
        directory: URL,
        sharedFolderOrigins: (@Sendable () async -> SharedFolderOrigins)? = nil,
        driver: any SupervisorMountDriver = SystemSupervisorMountDriver(),
        discoverDisks: @escaping @Sendable () -> [HostDisk] = MacOSExternalDiskDiscovery.discover,
        onSharedMountChange: (@Sendable (Set<SupervisorMount.Usage>) async -> Void)? = nil
    ) throws {
        self.directory = directory
        self.mountsDirectory = directory.appendingPathComponent("mounts", isDirectory: true)
        self.stateFile = directory.appendingPathComponent("mounts.plist")
        self.sharedFolderOrigins = sharedFolderOrigins
        self.driver = driver
        self.discoverDisks = discoverDisks
        self.onSharedMountChange = onSharedMountChange
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: mountsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if FileManager.default.fileExists(atPath: stateFile.path) {
            let data = try Data(contentsOf: stateFile)
            let state = try PropertyListDecoder().decode(PersistedState.self, from: data)
            for mount in state.mounts {
                mounts[mount.name] = mount
                states[mount.name] = .unknown
            }
            if let def = state.defaultBackupMount, mounts[def]?.usage == .backup {
                defaultBackupMount = def
            }
        }
    }

    func mountPoint(for name: String) -> URL {
        mountsDirectory.appendingPathComponent(name, isDirectory: true)
    }

    func claimedDiskUUIDs() -> Set<String> {
        Set(
            mounts.values
                .filter { $0.type == .disk }
                .compactMap { $0.uuid?.lowercased() }
        )
    }

    func mountStatus(named name: String) async -> (url: URL, mounted: Bool)? {
        guard let mount = mounts[name] else { return nil }
        if mount.type == .disk {
            if let partition = resolveDiskPartition(for: mount) {
                states[name] = .active
                return (partition.mountURL, true)
            }
            states[name] = states[name] == .failed ? .failed : .inactive
            return (mountPoint(for: name), false)
        }
        let url = mountPoint(for: name)
        let mounted = await driver.isMounted(at: url)
        return (url, mounted)
    }

    func backupMountURL(named name: String) -> URL? {
        guard let mount = mounts[name], mount.usage == .backup else { return nil }
        if mount.type == .disk {
            guard let partition = resolveDiskPartition(for: mount) else {
                states[name] = states[name] == .failed ? .failed : .inactive
                return nil
            }
            states[name] = .active
            return partition.mountURL
        }
        guard states[name] == .active else { return nil }
        return mountPoint(for: name)
    }

    func activeBackupMounts() -> [(name: String, url: URL)] {
        let disks = discoverDisks()
        var results: [(name: String, url: URL)] = []
        for mount in mounts.values.filter({ $0.usage == .backup }).sorted(by: { $0.name < $1.name }) {
            if mount.type == .disk {
                if let partition = resolveDiskPartition(for: mount, in: disks) {
                    states[mount.name] = .active
                    results.append((mount.name, partition.mountURL))
                } else {
                    states[mount.name] = states[mount.name] == .failed ? .failed : .inactive
                }
            } else if states[mount.name] == .active {
                results.append((mount.name, mountPoint(for: mount.name)))
            }
        }
        return results
    }

    func setOnSharedMountChange(_ handler: (@Sendable (Set<SupervisorMount.Usage>) async -> Void)?) {
        onSharedMountChange = handler
    }

    func activeSharedMounts(for usage: SupervisorMount.Usage) async -> [ActiveSharedMount] {
        guard usage == .media || usage == .share else { return [] }
        let matching = mounts.values
            .filter { $0.usage == usage }
            .sorted { $0.name < $1.name }
        guard !matching.isEmpty else { return [] }
        let disks = matching.contains(where: { $0.type == .disk }) ? discoverDisks() : []
        var results: [ActiveSharedMount] = []
        for mount in matching {
            if mount.type == .disk {
                if let partition = resolveDiskPartition(for: mount, in: disks) {
                    states[mount.name] = .active
                    results.append(ActiveSharedMount(
                        name: mount.name,
                        usage: usage,
                        url: partition.mountURL,
                        readOnly: mount.readOnly || partition.readOnly
                    ))
                } else {
                    states[mount.name] = states[mount.name] == .failed ? .failed : .inactive
                }
            } else {
                let target = mountPoint(for: mount.name)
                if await driver.isMounted(at: target) {
                    states[mount.name] = .active
                    results.append(ActiveSharedMount(
                        name: mount.name,
                        usage: usage,
                        url: target,
                        readOnly: mount.readOnly
                    ))
                }
            }
        }
        return results
    }

    func currentDefaultBackupMount() -> String? {
        guard let name = defaultBackupMount, mounts[name]?.usage == .backup else { return nil }
        return name
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.range == nil, request.upload == nil,
              let url = URLComponents(string: request.target), url.query == nil,
              url.scheme == nil, url.host == nil, url.percentEncodedPath == url.path else {
            return .error(400, "Invalid mount request")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0].isEmpty, parts[1] == "mounts" else {
            return .error(404, "Not found")
        }

        if parts.count == 2 {
            switch request.method {
            case "GET":
                guard validEmptyBody(request.body) else { return .error(400, "Invalid mount request") }
                return await listMounts()
            case "POST":
                return await createMount(body: request.body)
            default:
                return .error(405, "Method not allowed")
            }
        }

        if parts.count == 3, parts[2] == "options" {
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return updateOptions(body: request.body)
        }

        if parts.count == 3 {
            let name = String(parts[2])
            guard SupervisorMount.validName(name) else { return .error(400, "Invalid mount name") }
            switch request.method {
            case "PUT":
                return await updateMount(named: name, body: request.body)
            case "DELETE":
                guard validEmptyBody(request.body) else { return .error(400, "Invalid mount request") }
                return await deleteMount(named: name)
            default:
                return .error(405, "Method not allowed")
            }
        }

        if parts.count == 4, parts[3] == "reload" {
            let name = String(parts[2])
            guard SupervisorMount.validName(name) else { return .error(400, "Invalid mount name") }
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid mount request") }
            return await reloadMount(named: name)
        }

        return .error(404, "Not found")
    }

    private func listMounts() async -> SupervisorHTTPResponse {
        let disks = mounts.values.contains(where: { $0.type == .disk }) ? discoverDisks() : []
        var list: [[String: Any]] = []
        for name in mounts.keys.sorted() {
            guard let mount = mounts[name] else { continue }
            let state: SupervisorMount.State
            if mount.type == .disk {
                let connected = resolveDiskPartition(for: mount, in: disks) != nil
                state = connected ? .active : (states[name] == .failed ? .failed : .inactive)
            } else {
                let mounted = await driver.isMounted(at: mountPoint(for: name))
                state = mounted ? .active : (states[name] == .failed ? .failed : .unknown)
            }
            states[name] = state
            list.append(mount.jsonRepresentation(state: state))
        }
        let data: [String: Any] = [
            "default_backup_mount": defaultBackupMount.map { $0 as Any } ?? NSNull(),
            "mounts": list,
        ]
        return json(["result": "ok", "data": data])
    }

    private func createMount(body: Data) async -> SupervisorHTTPResponse {
        do {
            let mount = try parseMount(from: body, expectedName: nil, existing: nil)
            guard mounts[mount.name] == nil else {
                return .error(409, "Mount \(mount.name) already exists")
            }
            if mount.type == .disk {
                if let uuid = mount.uuid?.lowercased(), claimedDiskUUIDs().contains(uuid) {
                    return .error(409, "Disk partition \(uuid) is already mounted")
                }
            } else {
                let target = mountPoint(for: mount.name)
                try await driver.mount(mount, at: target)
            }
            mounts[mount.name] = mount
            states[mount.name] = .active
            try persist()
            await notifySharedMountChange([mount.usage])
            return json(["result": "ok", "data": [String: Any]()])
        } catch let error as SupervisorMountsError {
            return mapError(error)
        } catch {
            return .error(400, "Invalid mount configuration")
        }
    }

    private func updateMount(named name: String, body: Data) async -> SupervisorHTTPResponse {
        guard let existing = mounts[name] else {
            return .error(404, "Mount \(name) not found")
        }
        do {
            let updated = try parseMount(from: body, expectedName: name, existing: existing)
            if updated.type == .disk, let uuid = updated.uuid?.lowercased() {
                let claimedByOther = mounts.values.contains {
                    $0.name != name && $0.type == .disk && $0.uuid?.lowercased() == uuid
                }
                if claimedByOther {
                    return .error(409, "Disk partition \(uuid) is already mounted")
                }
            }
            let target = mountPoint(for: name)
            if existing.type != .disk {
                try? await driver.unmount(at: target)
            }
            if updated.type != .disk {
                do {
                    try await driver.mount(updated, at: target)
                } catch {
                    if existing.type != .disk {
                        try? await driver.mount(existing, at: target)
                    }
                    throw error
                }
            }
            mounts[name] = updated
            states[name] = .active
            if defaultBackupMount == name && updated.usage != .backup {
                defaultBackupMount = nil
            }
            try persist()
            await notifySharedMountChange([existing.usage, updated.usage])
            return json(["result": "ok", "data": [String: Any]()])
        } catch let error as SupervisorMountsError {
            return mapError(error)
        } catch {
            return .error(400, "Invalid mount configuration")
        }
    }

    private func deleteMount(named name: String) async -> SupervisorHTTPResponse {
        guard let mount = mounts[name] else {
            return .error(404, "Mount \(name) not found")
        }
        do {
            if mount.type != .disk {
                let target = mountPoint(for: name)
                try await driver.unmount(at: target)
                try? FileManager.default.removeItem(at: target)
            }
            mounts.removeValue(forKey: name)
            states.removeValue(forKey: name)
            if defaultBackupMount == name {
                defaultBackupMount = nil
            }
            try persist()
            if mount.usage == .media || mount.usage == .share {
                let folder: SupervisorAppMapping.Folder = mount.usage == .media ? .media : .share
                let origins = await sharedFolderOrigins?() ?? .default
                if let parent = try? SupervisorSharedFolders.prepare(
                    folder, in: directory, origins: origins
                ) {
                    SupervisorSharedFolders.removeEmptyNestedMountpoint(name: name, in: parent)
                }
            }
            await notifySharedMountChange([mount.usage])
            return json(["result": "ok", "data": [String: Any]()])
        } catch let error as SupervisorMountsError {
            return mapError(error)
        } catch {
            return .error(500, "Unable to delete mount")
        }
    }

    private func reloadMount(named name: String) async -> SupervisorHTTPResponse {
        guard let mount = mounts[name] else {
            return .error(404, "Mount \(name) not found")
        }
        if mount.type == .disk {
            if resolveDiskPartition(for: mount) != nil {
                states[name] = .active
                await notifySharedMountChange([mount.usage])
                return json(["result": "ok", "data": [String: Any]()])
            }
            states[name] = .failed
            return .error(500, "External disk for mount \(name) is not connected")
        }
        let target = mountPoint(for: name)
        do {
            try? await driver.unmount(at: target)
            try await driver.mount(mount, at: target)
            states[name] = .active
            await notifySharedMountChange([mount.usage])
            return json(["result": "ok", "data": [String: Any]()])
        } catch let error as SupervisorMountsError {
            states[name] = .failed
            return mapError(error)
        } catch {
            states[name] = .failed
            return .error(500, "Unable to reload mount")
        }
    }

    private func updateOptions(body: Data) -> SupervisorHTTPResponse {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return .error(400, "Invalid mount options")
        }
        let allowedKeys: Set<String> = ["default_backup_mount"]
        guard Set(object.keys).isSubset(of: allowedKeys),
              object.keys.contains("default_backup_mount") else {
            return .error(400, "Invalid mount options")
        }
        let value = object["default_backup_mount"]
        if value is NSNull {
            defaultBackupMount = nil
        } else if let name = value as? String {
            guard let mount = mounts[name], mount.usage == .backup else {
                return .error(400, "Default backup mount must be an existing backup mount")
            }
            defaultBackupMount = name
        } else {
            return .error(400, "Invalid default_backup_mount value")
        }
        do {
            try persist()
            return json(["result": "ok", "data": [String: Any]()])
        } catch {
            return .error(500, "Unable to save mount options")
        }
    }

    private func parseMount(
        from data: Data,
        expectedName: String?,
        existing: SupervisorMount?
    ) throws -> SupervisorMount {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SupervisorMountsError.invalidMount("Mount payload must be a JSON object")
        }
        let allowedKeys: Set<String> = [
            "name", "type", "usage", "server", "share", "path",
            "port", "username", "password", "version", "read_only",
            "device", "uuid", "filesystem",
        ]
        guard Set(object.keys).isSubset(of: allowedKeys) else {
            throw SupervisorMountsError.invalidMount("Unsupported mount option")
        }
        let name: String
        if let expectedName {
            if let provided = object["name"] as? String, provided != expectedName {
                throw SupervisorMountsError.invalidMount("Mount name does not match URL")
            }
            name = expectedName
        } else {
            guard let provided = object["name"] as? String else {
                throw SupervisorMountsError.invalidMount("Mount name is required")
            }
            name = provided
        }
        guard let rawType = object["type"] as? String,
              let type = SupervisorMount.MountType(rawValue: rawType),
              let rawUsage = object["usage"] as? String,
              let usage = SupervisorMount.Usage(rawValue: rawUsage) else {
            throw SupervisorMountsError.invalidMount("Mount type and usage are required")
        }
        var readOnly = false
        if let rawReadOnly = object["read_only"], !(rawReadOnly is NSNull) {
            guard let num = rawReadOnly as? NSNumber,
                  CFGetTypeID(num) == CFBooleanGetTypeID() else {
                throw SupervisorMountsError.invalidMount("Invalid read_only flag")
            }
            readOnly = num.boolValue
        }

        if type == .disk {
            let networkKeys: Set<String> = ["server", "share", "path", "port", "username", "password", "version"]
            if !Set(object.keys).isDisjoint(with: networkKeys) {
                throw SupervisorMountsError.invalidMount("Disk mount does not accept network mount options")
            }
            let rawDevice = (object["device"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let device = (rawDevice?.isEmpty == false) ? rawDevice : nil
            let rawUUID = (object["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let providedUUID = (rawUUID?.isEmpty == false) ? rawUUID?.lowercased() : nil
            let targetUUID = providedUUID ?? (device == nil ? existing?.uuid?.lowercased() : nil)

            guard device != nil || targetUUID != nil else {
                throw SupervisorMountsError.invalidMount("Disk mount requires device or uuid")
            }

            let partition = try resolveRequestedPartition(device: device, uuid: targetUUID)
            if partition.readOnly {
                if usage == .backup {
                    throw SupervisorMountsError.invalidMount("Read-only external disk cannot be used for backups")
                }
                readOnly = true
            }

            let mount = SupervisorMount(
                name: name,
                type: .disk,
                usage: usage,
                server: nil,
                share: nil,
                path: nil,
                port: nil,
                username: nil,
                password: nil,
                version: nil,
                uuid: partition.uuid.lowercased(),
                filesystem: partition.filesystem,
                readOnly: readOnly
            )
            try mount.validate()
            return mount
        }

        if object["device"] != nil || object["uuid"] != nil || object["filesystem"] != nil {
            throw SupervisorMountsError.invalidMount("Unsupported mount option")
        }
        guard let server = object["server"] as? String else {
            throw SupervisorMountsError.invalidMount("Mount type, usage, and server are required")
        }
        var port: UInt16?
        if let rawPort = object["port"], !(rawPort is NSNull) {
            guard let num = rawPort as? NSNumber,
                  CFGetTypeID(num) != CFBooleanGetTypeID(),
                  let intVal = Int(exactly: num), (1...65535).contains(intVal) else {
                throw SupervisorMountsError.invalidMount("Invalid port")
            }
            port = UInt16(intVal)
        }
        let mount = SupervisorMount(
            name: name,
            type: type,
            usage: usage,
            server: server,
            share: object["share"] as? String,
            path: object["path"] as? String,
            port: port,
            username: object["username"] as? String,
            password: object["password"] as? String,
            version: object["version"] as? String,
            uuid: nil,
            filesystem: nil,
            readOnly: readOnly
        )
        try mount.validate()
        return mount
    }

    private func resolveRequestedPartition(device: String?, uuid: String?) throws -> HostDiskPartition {
        let partitions = discoverDisks().flatMap(\.partitions).filter(\.mountable)
        if let uuid {
            guard let match = partitions.first(where: { $0.uuid.lowercased() == uuid }) else {
                throw SupervisorMountsError.invalidMount("External disk partition \(uuid) not found")
            }
            if let device, match.device != device {
                throw SupervisorMountsError.invalidMount("Device \(device) does not match partition UUID \(uuid)")
            }
            return match
        }
        if let device {
            guard let match = partitions.first(where: { $0.device == device }) else {
                throw SupervisorMountsError.invalidMount("External disk device \(device) not found")
            }
            return match
        }
        throw SupervisorMountsError.invalidMount("Disk mount requires device or uuid")
    }

    private func resolveDiskPartition(for mount: SupervisorMount, in disks: [HostDisk]? = nil) -> HostDiskPartition? {
        guard mount.type == .disk, let uuid = mount.uuid?.lowercased() else { return nil }
        let source = disks ?? discoverDisks()
        return source.flatMap(\.partitions).first { $0.mountable && $0.uuid.lowercased() == uuid }
    }

    private func validEmptyBody(_ body: Data) -> Bool {
        if body.isEmpty { return true }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return object.isEmpty
    }

    private func notifySharedMountChange(_ usages: Set<SupervisorMount.Usage>) async {
        let shared = usages.filter { $0 == .media || $0 == .share }
        guard !shared.isEmpty, let onSharedMountChange else { return }
        await onSharedMountChange(shared)
    }

    private func persist() throws {
        let state = PersistedState(
            version: 1,
            defaultBackupMount: defaultBackupMount,
            mounts: mounts.values.sorted { $0.name < $1.name }
        )
        let data = try PropertyListEncoder().encode(state)
        try data.write(to: stateFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateFile.path)
    }

    private func mapError(_ error: SupervisorMountsError) -> SupervisorHTTPResponse {
        switch error {
        case .invalidMount(let message): .error(400, message)
        case .alreadyExists(let name): .error(409, "Mount \(name) already exists")
        case .notFound(let name): .error(404, "Mount \(name) not found")
        case .mountFailed(let message): .error(500, message)
        }
    }

    private func json(_ object: [String: Any]) -> SupervisorHTTPResponse {
        guard let body = try? JSONSerialization.data(withJSONObject: object) else {
            return .error(500, "Unable to encode response")
        }
        return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
    }
}
