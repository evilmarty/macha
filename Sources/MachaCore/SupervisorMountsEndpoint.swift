import Darwin
import Foundation

struct SupervisorMount: Codable, Equatable, Sendable {
    enum MountType: String, Codable, Sendable {
        case cifs
        case nfs
    }

    enum Usage: String, Codable, Sendable {
        case backup
        case media
        case share
    }

    enum State: String, Codable, Sendable {
        case active
        case failed
        case unknown
    }

    let name: String
    let type: MountType
    let usage: Usage
    let server: String
    let share: String?
    let path: String?
    let port: UInt16?
    let username: String?
    let password: String?
    let version: String?
    let readOnly: Bool

    static let supportedCIFSVersions: Set<String> = ["2.0", "2.1", "3.0", "3.1.1"]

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
        guard Self.validName(name), Self.validServer(server) else {
            throw SupervisorMountsError.invalidMount("Invalid mount name or server")
        }
        if let port, port == 0 {
            throw SupervisorMountsError.invalidMount("Invalid mount port")
        }
        switch type {
        case .cifs:
            guard let share, !share.isEmpty, !share.contains(".."), !share.hasPrefix("/"),
                  path == nil else {
                throw SupervisorMountsError.invalidMount("CIFS mount requires a valid share")
            }
            if let version, !Self.supportedCIFSVersions.contains(version) {
                throw SupervisorMountsError.invalidMount("Unsupported CIFS version")
            }
        case .nfs:
            guard let path, path.hasPrefix("/"), !path.contains(".."),
                  share == nil, username == nil, password == nil, version == nil else {
                throw SupervisorMountsError.invalidMount("NFS mount requires an absolute path")
            }
        }
    }

    func jsonRepresentation(state: State) -> [String: Any] {
        var result: [String: Any] = [
            "name": name,
            "type": type.rawValue,
            "usage": usage.rawValue,
            "server": server,
            "read_only": readOnly,
            "state": state.rawValue,
        ]
        if let share { result["share"] = share }
        if let path { result["path"] = path }
        if let port { result["port"] = Int(port) }
        if let version { result["version"] = version }
        if let username { result["username"] = username }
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
            let hostPart = mount.port.map { "\(mount.server):\($0)" } ?? mount.server
            let encodedShare = (mount.share ?? "").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? (mount.share ?? "")
            arguments += ["//\(authority)\(hostPart)/\(encodedShare)", mountPoint.path]
        case .nfs:
            executable = "/sbin/mount_nfs"
            var opts: [String] = ["resvport"]
            if mount.readOnly { opts.append("rdonly") }
            if let port = mount.port { opts.append("port=\(port)") }
            arguments += ["-o", opts.joined(separator: ","), "\(mount.server):\(mount.path ?? "/")", mountPoint.path]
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
    private struct PersistedState: Codable {
        let version: Int
        var defaultBackupMount: String?
        var mounts: [SupervisorMount]
    }

    private let directory: URL
    private let mountsDirectory: URL
    private let stateFile: URL
    private let driver: any SupervisorMountDriver
    private var mounts: [String: SupervisorMount] = [:]
    private var states: [String: SupervisorMount.State] = [:]
    private var defaultBackupMount: String?

    init(directory: URL, driver: any SupervisorMountDriver = SystemSupervisorMountDriver()) throws {
        self.directory = directory
        self.mountsDirectory = directory.appendingPathComponent("mounts", isDirectory: true)
        self.stateFile = directory.appendingPathComponent("mounts.plist")
        self.driver = driver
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

    func mountStatus(named name: String) async -> (url: URL, mounted: Bool)? {
        guard mounts[name] != nil else { return nil }
        let url = mountPoint(for: name)
        let mounted = await driver.isMounted(at: url)
        return (url, mounted)
    }

    func backupMountURL(named name: String) -> URL? {
        guard let mount = mounts[name], mount.usage == .backup,
              states[name] == .active else { return nil }
        return mountPoint(for: name)
    }

    func activeBackupMounts() -> [(name: String, url: URL)] {
        mounts.values
            .filter { $0.usage == .backup && states[$0.name] == .active }
            .sorted { $0.name < $1.name }
            .map { ($0.name, mountPoint(for: $0.name)) }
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
                guard request.body.isEmpty else { return .error(400, "Invalid mount request") }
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
                guard request.body.isEmpty else { return .error(400, "Invalid mount request") }
                return await deleteMount(named: name)
            default:
                return .error(405, "Method not allowed")
            }
        }

        if parts.count == 4, parts[3] == "reload" {
            let name = String(parts[2])
            guard SupervisorMount.validName(name) else { return .error(400, "Invalid mount name") }
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            guard request.body.isEmpty else { return .error(400, "Invalid mount request") }
            return await reloadMount(named: name)
        }

        return .error(404, "Not found")
    }

    private func listMounts() async -> SupervisorHTTPResponse {
        var list: [[String: Any]] = []
        for name in mounts.keys.sorted() {
            guard let mount = mounts[name] else { continue }
            let mounted = await driver.isMounted(at: mountPoint(for: name))
            let state: SupervisorMount.State = mounted ? .active : (states[name] == .failed ? .failed : .unknown)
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
            let mount = try parseMount(from: body, expectedName: nil)
            guard mounts[mount.name] == nil else {
                return .error(409, "Mount \(mount.name) already exists")
            }
            let target = mountPoint(for: mount.name)
            try await driver.mount(mount, at: target)
            mounts[mount.name] = mount
            states[mount.name] = .active
            try persist()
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
            let updated = try parseMount(from: body, expectedName: name)
            let target = mountPoint(for: name)
            try? await driver.unmount(at: target)
            do {
                try await driver.mount(updated, at: target)
            } catch {
                // Attempt to restore previous mount on failure.
                try? await driver.mount(existing, at: target)
                throw error
            }
            mounts[name] = updated
            states[name] = .active
            if defaultBackupMount == name && updated.usage != .backup {
                defaultBackupMount = nil
            }
            try persist()
            return json(["result": "ok", "data": [String: Any]()])
        } catch let error as SupervisorMountsError {
            return mapError(error)
        } catch {
            return .error(400, "Invalid mount configuration")
        }
    }

    private func deleteMount(named name: String) async -> SupervisorHTTPResponse {
        guard mounts[name] != nil else {
            return .error(404, "Mount \(name) not found")
        }
        let target = mountPoint(for: name)
        do {
            try await driver.unmount(at: target)
            try? FileManager.default.removeItem(at: target)
            mounts.removeValue(forKey: name)
            states.removeValue(forKey: name)
            if defaultBackupMount == name {
                defaultBackupMount = nil
            }
            try persist()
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
        let target = mountPoint(for: name)
        do {
            try? await driver.unmount(at: target)
            try await driver.mount(mount, at: target)
            states[name] = .active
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

    private func parseMount(from data: Data, expectedName: String?) throws -> SupervisorMount {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SupervisorMountsError.invalidMount("Mount payload must be a JSON object")
        }
        let allowedKeys: Set<String> = [
            "name", "type", "usage", "server", "share", "path",
            "port", "username", "password", "version", "read_only",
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
              let usage = SupervisorMount.Usage(rawValue: rawUsage),
              let server = object["server"] as? String else {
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
        var readOnly = false
        if let rawReadOnly = object["read_only"], !(rawReadOnly is NSNull) {
            guard let num = rawReadOnly as? NSNumber,
                  CFGetTypeID(num) == CFBooleanGetTypeID() else {
                throw SupervisorMountsError.invalidMount("Invalid read_only flag")
            }
            readOnly = num.boolValue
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
            readOnly: readOnly
        )
        try mount.validate()
        return mount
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
