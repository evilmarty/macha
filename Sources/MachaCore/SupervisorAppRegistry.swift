import Darwin
import Foundation

enum SupervisorAppRole: String, Codable, Sendable {
    case `default`, homeassistant, backup, manager, admin
}

enum SupervisorAppBoot: String, Codable, Sendable {
    case auto, manual
}

enum SupervisorAppBootConfig: String, Codable, Sendable {
    case auto, manual
    case manualOnly = "manual_only"
}

enum SupervisorAppWatchdog {
    static func validTemplate(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 1024,
            !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            return false
        }
        return resolvedURL(template: value, host: "127.0.0.1", ingressPort: 8099) != nil
    }

    static func resolvedURL(template: String, host: String, ingressPort: UInt16? = nil) -> URL? {
        var expanded = template.replacingOccurrences(of: "[HOST]", with: host)
        if let ingressPort {
            expanded = expanded.replacingOccurrences(of: "[PORT:ingress]", with: String(ingressPort))
        }
        // Replace [PORT:<number>] placeholders with the port number.
        while let start = expanded.range(of: "[PORT:") {
            guard let end = expanded[start.upperBound...].firstIndex(of: "]") else { return nil }
            let portToken = String(expanded[start.upperBound..<end])
            guard let port = UInt16(portToken), port > 0 else { return nil }
            expanded.replaceSubrange(start.lowerBound...end, with: String(port))
        }
        guard !expanded.contains("["), !expanded.contains("]"),
            let components = URLComponents(string: expanded),
            let scheme = components.scheme?.lowercased(),
            ["http", "https", "tcp"].contains(scheme),
            let parsedHost = components.host, !parsedHost.isEmpty
        else {
            return nil
        }
        if scheme == "tcp", components.port == nil {
            return nil
        }
        return components.url
    }
}

struct SupervisorAppServiceAccess: Codable, Equatable, Sendable {
    enum Role: String, Codable, Sendable {
        case need, want, provide
    }

    let service: String
    let role: Role

    var declaration: String { "\(service):\(role.rawValue)" }
}

struct SupervisorAppPort: Codable, Equatable, Sendable {
    enum Transport: String, Codable, Sendable {
        case tcp, udp
    }

    let host: UInt16
    let guest: UInt16
    let transport: Transport

    init(host: UInt16, guest: UInt16, transport: Transport = .tcp) {
        self.host = host
        self.guest = guest
        self.transport = transport
    }

    var key: String { "\(guest)/\(transport.rawValue)" }
}

struct SupervisorAppIngress: Codable, Equatable, Sendable {
    static let dynamicPortRange: ClosedRange<UInt16> = 62000...65500

    let port: UInt16
    let entry: String
    let admin: Bool
    let title: String
    let icon: String
    let stream: Bool?
    let dynamicPort: Bool
    var panel: Bool

    init(
        port: UInt16, entry: String, admin: Bool, title: String = "",
        icon: String = "mdi:puzzle", stream: Bool = false, dynamicPort: Bool = false, panel: Bool = false
    ) {
        self.port = port
        self.entry = entry
        self.admin = admin
        self.title = title
        self.icon = icon
        self.stream = stream
        self.dynamicPort = dynamicPort
        self.panel = panel
    }
}

struct SupervisorAppMapping: Codable, Equatable, Sendable {
    enum Folder: String, CaseIterable, Codable, Sendable {
        case share, media, ssl, backup, data
        case localApps = "local_apps"
        case addons
        case allAppConfigs = "all_app_configs"
        case allAddonConfigs = "all_addon_configs"
        case appConfig = "app_config"
        case addonConfig = "addon_config"
        case config
        case homeAssistantConfig = "homeassistant_config"
    }

    let folder: Folder
    let readOnly: Bool
    var path: String? = nil

    var destination: String {
        if let path { return path }
        switch folder {
        case .localApps: return "/local_apps"
        case .addons: return "/addons"
        case .allAppConfigs: return "/app_configs"
        case .allAddonConfigs: return "/addon_configs"
        case .appConfig, .addonConfig: return "/config"
        case .homeAssistantConfig: return "/homeassistant"
        default: return "/\(folder.rawValue)"
        }
    }

    static func validDestination(_ path: String, data: Bool = false) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count <= 1024, !path.utf8.contains(0) else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count > 1, components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
            let first = components.dropFirst().first,
            !["proc", "sys", "dev", "run"].contains(first),
            data || first != "data"
        else { return false }
        return true
    }
}

struct SupervisorAppUlimit: Codable, Equatable, Sendable {
    static let supportedNames: Set<String> = [
        "RLIMIT_AS", "RLIMIT_CORE", "RLIMIT_CPU", "RLIMIT_DATA",
        "RLIMIT_FSIZE", "RLIMIT_LOCKS", "RLIMIT_MEMLOCK", "RLIMIT_MSGQUEUE",
        "RLIMIT_NICE", "RLIMIT_NOFILE", "RLIMIT_NPROC", "RLIMIT_RSS",
        "RLIMIT_RTPRIO", "RLIMIT_RTTIME", "RLIMIT_SIGPENDING", "RLIMIT_STACK",
    ]

    let name: String
    let soft: UInt64
    let hard: UInt64

    static func canonicalName(_ raw: String) -> String? {
        let upper = raw.uppercased()
        let prefixed = upper.hasPrefix("RLIMIT_") ? upper : "RLIMIT_\(upper)"
        return supportedNames.contains(prefixed) ? prefixed : nil
    }

    var isValid: Bool {
        Self.supportedNames.contains(name) && soft <= hard
    }
}

struct SupervisorAppRecord: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case stopped, starting, running, stopping, interrupted
    }

    let slug: String
    let image: String
    let imageDigest: String
    let version: String
    var options: Data
    let optionsSchema: Data?
    let supervisorAPI: Bool
    let supervisorRole: SupervisorAppRole?
    let homeAssistantAPI: Bool
    let authAPI: Bool?
    let services: [SupervisorAppServiceAccess]?
    let discovery: [String]?
    let environment: [String: String]
    var ports: [SupervisorAppPort]
    var ingress: SupervisorAppIngress?
    let useInit: Bool
    let tmpfs: Bool
    let stdin: Bool
    let ulimits: [SupervisorAppUlimit]
    let journald: Bool
    let realtime: Bool?
    let uart: Bool?
    let audio: Bool?
    var audioInput: String?
    var audioOutput: String?
    let mappings: [SupervisorAppMapping]?
    var boot: SupervisorAppBoot
    let bootConfig: SupervisorAppBootConfig
    var autoUpdate: Bool
    var watchdog: Bool
    let watchdogURL: String?
    var protected: Bool
    var systemManaged: Bool
    var systemManagedConfigEntry: String?
    var state: State

    var usesAuthAPI: Bool { authAPI ?? false }
    var usesRealtime: Bool { realtime ?? false }
    var usesUART: Bool { uart ?? false }
    var usesAudio: Bool { audio ?? false }
    var declaredServices: [SupervisorAppServiceAccess] { services ?? [] }
    var declaredDiscovery: [String] { discovery ?? [] }

    init(
        slug: String, image: String, imageDigest: String, version: String, options: Data,
        optionsSchema: Data? = nil, supervisorAPI: Bool = false, supervisorRole: SupervisorAppRole? = nil,
        homeAssistantAPI: Bool = false, authAPI: Bool? = nil,
        services: [SupervisorAppServiceAccess]? = nil,
        discovery: [String]? = nil,
        environment: [String: String] = [:], ports: [SupervisorAppPort] = [],
        ingress: SupervisorAppIngress? = nil,
        useInit: Bool = true, tmpfs: Bool = false, stdin: Bool = false,
        ulimits: [SupervisorAppUlimit] = [], journald: Bool = false,
        realtime: Bool? = nil, uart: Bool? = nil, audio: Bool? = nil,
        audioInput: String? = nil, audioOutput: String? = nil,
        mappings: [SupervisorAppMapping]? = nil,
        boot: SupervisorAppBoot = .manual, bootConfig: SupervisorAppBootConfig = .auto,
        autoUpdate: Bool = false, watchdog: Bool = false, watchdogURL: String? = nil,
        protected: Bool = true, systemManaged: Bool = false,
        systemManagedConfigEntry: String? = nil, state: State
    ) {
        self.slug = slug
        self.image = image
        self.imageDigest = imageDigest
        self.version = version
        self.options = options
        self.optionsSchema = optionsSchema
        self.supervisorAPI = supervisorAPI
        self.supervisorRole = supervisorRole
        self.homeAssistantAPI = homeAssistantAPI
        self.authAPI = authAPI
        self.services = services
        self.discovery = discovery
        self.environment = environment
        self.ports = ports
        self.ingress = ingress
        self.useInit = useInit
        self.tmpfs = tmpfs
        self.stdin = stdin
        self.ulimits = ulimits
        self.journald = journald
        self.realtime = realtime
        self.uart = uart
        self.audio = audio
        self.audioInput = audioInput
        self.audioOutput = audioOutput
        self.mappings = mappings
        self.boot = boot
        self.bootConfig = bootConfig
        self.autoUpdate = autoUpdate
        self.watchdog = watchdog
        self.watchdogURL = watchdogURL
        self.protected = protected
        self.systemManaged = systemManaged
        self.systemManagedConfigEntry = systemManagedConfigEntry
        self.state = state
    }

    static func validSlug(_ value: String) -> Bool {
        let slug = value.utf8
        return !slug.isEmpty && slug.count <= 128 && value != "." && value != ".."
            && slug.allSatisfy {
                (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46
            }
    }
}

enum SupervisorAppRegistryError: LocalizedError {
    case invalidDirectory
    case invalidRecord
    case duplicate
    case notFound
    case invalidTransition
    case inUse
    case storageUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidDirectory: "The app state directory is not private or is invalid."
        case .invalidRecord: "The app state is invalid and requires manual attention."
        case .duplicate: "The app is already registered."
        case .notFound: "The app is not registered."
        case .invalidTransition: "The app cannot make that state transition."
        case .inUse: "The app state directory is already open."
        case .storageUnavailable: "App state storage failed; reopen it before continuing."
        }
    }
}

actor SupervisorAppRegistry {
    private struct Snapshot: Codable {
        let version: Int
        let apps: [SupervisorAppRecord]
    }

    private static let stateName = "installed.plist"
    private static let maximumBytes = 16 * 1024 * 1024
    private let directoryFD: Int32
    private let onChange: (@Sendable ([SupervisorAppRecord]) -> Void)?
    private var apps: [String: SupervisorAppRecord]
    private var storageFailed = false

    // The parent Supervisor must hold its exclusive lock while this registry is open.
    init(directory: URL, onChange: (@Sendable ([SupervisorAppRecord]) -> Void)? = nil) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Self.posixError() }
            guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
                throw SupervisorAppRegistryError.invalidDirectory
            }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw SupervisorAppRegistryError.inUse }
                throw Self.posixError()
            }
            let loaded = try Self.read(fd)
            directoryFD = fd
            self.onChange = onChange
            apps = loaded
        } catch {
            close(fd)
            throw error
        }
    }

    static func readSnapshot(in directory: URL) throws -> [SupervisorAppRecord] {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return [] }
            throw posixError()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw SupervisorAppRegistryError.invalidDirectory
        }
        return try read(fd).values.sorted { $0.slug < $1.slug }
    }

    deinit { close(directoryFD) }

    func all() throws -> [SupervisorAppRecord] {
        try ensureAvailable()
        return apps.values.sorted { $0.slug < $1.slug }
    }

    func get(_ slug: String) throws -> SupervisorAppRecord? {
        try ensureAvailable()
        return apps[slug]
    }

    func register(_ record: SupervisorAppRecord) throws {
        try ensureAvailable()
        guard Self.valid(record), record.state == .stopped else { throw SupervisorAppRegistryError.invalidRecord }
        guard apps[record.slug] == nil else { throw SupervisorAppRegistryError.duplicate }
        var next = apps
        next[record.slug] = record
        try save(next)
    }

    func replace(_ replacement: SupervisorAppRecord) throws {
        try ensureAvailable()
        guard let current = apps[replacement.slug] else { throw SupervisorAppRegistryError.notFound }
        guard current.state == .stopped || current.state == .interrupted else {
            throw SupervisorAppRegistryError.invalidTransition
        }
        guard Self.valid(replacement), replacement.state == current.state else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        var next = apps
        next[replacement.slug] = replacement
        try save(next)
    }

    func unregister(_ slug: String) throws {
        try ensureAvailable()
        guard let record = apps[slug] else { throw SupervisorAppRegistryError.notFound }
        guard record.state == .stopped || record.state == .interrupted else {
            throw SupervisorAppRegistryError.invalidTransition
        }
        var next = apps
        next.removeValue(forKey: slug)
        try save(next)
    }

    func setState(_ state: SupervisorAppRecord.State, for slug: String) throws {
        try ensureAvailable()
        guard var record = apps[slug] else { throw SupervisorAppRegistryError.notFound }
        if record.state == state { return }
        switch (record.state, state) {
        case (.stopped, .starting), (.interrupted, .starting), (.interrupted, .stopped),
            (.starting, .running), (.starting, .interrupted),
            (.running, .stopping), (.running, .interrupted),
            (.stopping, .stopped), (.stopping, .interrupted):
            break
        default:
            throw SupervisorAppRegistryError.invalidTransition
        }
        record.state = state
        var next = apps
        next[slug] = record
        try save(next)
    }

    func configure(
        _ slug: String, options: Data? = nil, panel: Bool? = nil,
        boot: SupervisorAppBoot? = nil, autoUpdate: Bool? = nil,
        watchdog: Bool? = nil, ports: [SupervisorAppPort]? = nil,
        audioInput: String?? = nil, audioOutput: String?? = nil
    ) throws {
        try ensureAvailable()
        guard var record = apps[slug] else { throw SupervisorAppRegistryError.notFound }
        guard record.state == .stopped || record.state == .interrupted || record.state == .running else {
            throw SupervisorAppRegistryError.invalidTransition
        }
        if let options { record.options = options }
        if let panel {
            guard record.ingress != nil else { throw SupervisorAppRegistryError.invalidTransition }
            record.ingress?.panel = panel
        }
        if let boot {
            guard !(record.bootConfig == .manualOnly && boot == .auto) else {
                throw SupervisorAppRegistryError.invalidRecord
            }
            record.boot = boot
        }
        if let autoUpdate { record.autoUpdate = autoUpdate }
        if let watchdog { record.watchdog = watchdog }
        if let ports { record.ports = ports }
        if let audioInput { record.audioInput = audioInput }
        if let audioOutput { record.audioOutput = audioOutput }
        guard Self.valid(record) else { throw SupervisorAppRegistryError.invalidRecord }
        var next = apps
        next[slug] = record
        try save(next)
    }

    func setProtected(_ protected: Bool, for slug: String) throws {
        try ensureAvailable()
        guard var record = apps[slug] else { throw SupervisorAppRegistryError.notFound }
        guard record.state == .stopped || record.state == .interrupted || record.state == .running else {
            throw SupervisorAppRegistryError.invalidTransition
        }
        record.protected = protected
        guard Self.valid(record) else { throw SupervisorAppRegistryError.invalidRecord }
        var next = apps
        next[slug] = record
        try save(next)
    }

    func setSystemOptions(systemManaged: Bool, configEntry: String?, for slug: String) throws {
        try ensureAvailable()
        guard var record = apps[slug] else { throw SupervisorAppRegistryError.notFound }
        guard record.state == .stopped || record.state == .interrupted || record.state == .running else {
            throw SupervisorAppRegistryError.invalidTransition
        }
        record.systemManaged = systemManaged
        record.systemManagedConfigEntry = systemManaged ? configEntry : nil
        guard Self.valid(record) else { throw SupervisorAppRegistryError.invalidRecord }
        var next = apps
        next[slug] = record
        try save(next)
    }

    // Only call after the guest fence establishes that no previous guest can run.
    func recoverAfterGuestsStopped() throws {
        try ensureAvailable()
        var next = apps
        for (slug, var record) in apps where record.state != .stopped && record.state != .interrupted {
            record.state = .interrupted
            next[slug] = record
        }
        if next != apps { try save(next) }
    }

    private func ensureAvailable() throws {
        if storageFailed { throw SupervisorAppRegistryError.storageUnavailable }
    }

    private func save(_ next: [String: SupervisorAppRecord]) throws {
        let data = try PropertyListEncoder().encode(
            Snapshot(version: 1, apps: next.values.sorted { $0.slug < $1.slug }))
        guard data.count <= Self.maximumBytes else { throw SupervisorAppRegistryError.invalidRecord }
        let name = ".\(UUID().uuidString.lowercased()).tmp"
        let fd = openat(directoryFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            storageFailed = true
            throw Self.posixError()
        }
        var isOpen = true
        do {
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : Self.posixError() }
                    offset += count
                }
            }
            guard fcntl(fd, F_FULLFSYNC) == 0 else { throw Self.posixError() }
            let closeResult = close(fd)
            isOpen = false
            guard closeResult == 0 else { throw Self.posixError() }
            guard renameat(directoryFD, name, directoryFD, Self.stateName) == 0,
                fsync(directoryFD) == 0
            else { throw Self.posixError() }
            apps = next
            onChange?(next.values.sorted { $0.slug < $1.slug })
        } catch {
            storageFailed = true
            if isOpen { close(fd) }
            if unlinkat(directoryFD, name, 0) != 0 && errno != ENOENT { throw Self.posixError() }
            throw error
        }
    }

    private static func read(_ root: Int32) throws -> [String: SupervisorAppRecord] {
        let fd = openat(root, stateName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return [:] }
            throw posixError()
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0, info.st_nlink == 1,
            info.st_size > 0, info.st_size <= maximumBytes
        else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= maximumBytes else { throw SupervisorAppRegistryError.invalidRecord }
        }
        guard let snapshot = try? PropertyListDecoder().decode(Snapshot.self, from: data), snapshot.version == 1 else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        var result: [String: SupervisorAppRecord] = [:]
        for app in snapshot.apps {
            guard valid(app), result[app.slug] == nil else { throw SupervisorAppRegistryError.invalidRecord }
            result[app.slug] = app
        }
        return result
    }

    static func valid(_ app: SupervisorAppRecord) -> Bool {
        guard SupervisorAppRecord.validSlug(app.slug),
            app.ingress.map({ ingress in
                ingress.port > 0 && ingress.entry.utf8.count <= 1024 && ingress.title.utf8.count <= 256
                    && !ingress.title.unicodeScalars.contains(where: {
                        CharacterSet.controlCharacters.contains($0)
                    }) && !ingress.icon.isEmpty && ingress.icon.utf8.count <= 128
                    && ingress.icon.utf8.allSatisfy({ (33...126).contains($0) })
                    && !app.ports.contains(where: { $0.transport == .tcp && $0.guest == ingress.port })
                    && !ingress.entry.hasPrefix("/")
                    && ingress.entry.utf8.allSatisfy({
                        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                            || [45, 46, 47, 95, 126].contains($0)
                    })
                    && ingress.entry.split(separator: "/", omittingEmptySubsequences: false)
                        .allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\\") })
            }) ?? true,
            !app.image.isEmpty, app.image.utf8.count <= 1024,
            app.imageDigest.hasPrefix("sha256:"), app.imageDigest.utf8.count == 71,
            app.imageDigest.dropFirst(7).utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            }),
            !app.version.isEmpty, app.version.utf8.count <= 256,
            app.options.count <= 1_048_576,
            (try? JSONSerialization.jsonObject(with: app.options)) is [String: Any],
            app.optionsSchema.map({
                $0.count <= 1_048_576 && (try? JSONSerialization.jsonObject(with: $0)) is [String: Any]
            }) ?? true,
            app.environment.count <= 64,
            app.environment.allSatisfy({ key, value in
                !key.isEmpty && key.utf8.count <= 128
                    && ![
                        "SUPERVISOR", "SUPERVISOR_API", "SUPERVISOR_SOCKET",
                        "SUPERVISOR_TOKEN", "HASSIO_TOKEN",
                    ].contains(key)
                    && key.utf8.allSatisfy {
                        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
                    } && value.utf8.count <= 4096 && !value.utf8.contains(0)
            }),
            app.ports.count <= 64, app.ports.allSatisfy({ $0.host != 0 && $0.guest != 0 }),
            Set(app.ports.map { "\($0.host)/\($0.transport.rawValue)" }).count == app.ports.count,
            Set(app.ports.map(\.key)).count == app.ports.count,
            app.ulimits.count <= 16, app.ulimits.allSatisfy(\.isValid),
            Set(app.ulimits.map(\.name)).count == app.ulimits.count,
            (app.mappings?.count ?? 0) <= SupervisorAppMapping.Folder.allCases.count,
            Set((app.mappings ?? []).map(\.folder)).count == (app.mappings?.count ?? 0),
            (app.mappings ?? []).allSatisfy({
                SupervisorAppMapping.validDestination($0.destination, data: $0.folder == .data)
            }),
            app.systemManagedConfigEntry.map({ entry in
                app.systemManaged && !entry.isEmpty && entry.utf8.count <= 256
                    && !entry.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            }) ?? true,
            !(app.bootConfig == .manualOnly && app.boot == .auto),
            app.audioInput.map({ app.usesAudio && HostAudioDeviceInfo.isValidProfileName($0) }) ?? true,
            app.audioOutput.map({ app.usesAudio && HostAudioDeviceInfo.isValidProfileName($0) }) ?? true,
            app.watchdogURL.map({ SupervisorAppWatchdog.validTemplate($0) }) ?? true
        else { return false }
        var paths = (app.mappings ?? []).map(\.destination)
        if !(app.mappings ?? []).contains(where: { $0.folder == .data }) { paths.append("/data") }
        for (index, path) in paths.enumerated() {
            guard
                !paths.dropFirst(index + 1).contains(where: {
                    $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/")
                })
            else { return false }
        }
        return true
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
