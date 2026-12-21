import CoreFoundation
import Darwin
import Foundation

public enum SharedFolder: String, CaseIterable, Codable, Hashable, Sendable {
    case media = "media"
    case share = "share"
    case ssl = "ssl"
    case backup = "backup"
    case appConfigs = "app_configs"

    public var mountPath: String {
        switch self {
        case .media: "/media"
        case .share: "/share"
        case .ssl: "/ssl"
        case .backup: "/backup"
        case .appConfigs: "/app_configs"
        }
    }

    public var displayName: String {
        switch self {
        case .media: "Media"
        case .share: "Share"
        case .ssl: "SSL"
        case .backup: "Backups"
        case .appConfigs: "App Configs"
        }
    }

    public var mountedInCore: Bool {
        switch self {
        case .media, .share, .ssl: true
        case .backup, .appConfigs: false
        }
    }

    public var requiresPrivatePermissions: Bool {
        self == .ssl
    }

    public func defaultURL(in dataDirectory: URL) -> URL {
        switch self {
        case .media: dataDirectory.appendingPathComponent("media", isDirectory: true)
        case .share: dataDirectory.appendingPathComponent("share", isDirectory: true)
        case .ssl: dataDirectory.appendingPathComponent("ssl", isDirectory: true)
        case .backup: dataDirectory.appendingPathComponent("backups/local", isDirectory: true)
        case .appConfigs: dataDirectory.appendingPathComponent("app_configs", isDirectory: true)
        }
    }
}

public enum SharedFolderValidationError: LocalizedError, Equatable, Sendable {
    case relativePath(String)
    case doesNotExist(String)
    case notADirectory(String)
    case symlinkNotAllowed(String)
    case notOwnedByCurrentUser(String)
    case insecurePermissions(String, requiresPrivate: Bool)
    case unreadableOrUnwritable(String)

    public var errorDescription: String? {
        switch self {
        case .relativePath(let path):
            "Folder path must be an absolute path: \(path)"
        case .doesNotExist(let path):
            "The selected folder does not exist: \(path)"
        case .notADirectory(let path):
            "The selected path is not a directory: \(path)"
        case .symlinkNotAllowed(let path):
            "Symbolic links cannot be used as shared folder origins: \(path)"
        case .notOwnedByCurrentUser(let path):
            "The selected folder must be owned by your user account: \(path)"
        case .insecurePermissions(let path, let requiresPrivate):
            if requiresPrivate {
                "The SSL folder must only be accessible by your user (permissions 700): \(path)"
            } else {
                "The selected folder must not be group- or world-writable: \(path)"
            }
        case .unreadableOrUnwritable(let path):
            "The selected folder must be readable and writable by your user: \(path)"
        }
    }
}

public struct SharedFolderOrigins: Equatable, Sendable {
    public private(set) var customPaths: [SharedFolder: String]

    public static let `default` = SharedFolderOrigins()

    public init(customPaths: [SharedFolder: String] = [:]) {
        self.customPaths = customPaths
    }

    public func customURL(for folder: SharedFolder) -> URL? {
        guard let path = customPaths[folder] else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    public func resolvedURL(for folder: SharedFolder, in dataDirectory: URL) -> URL {
        customURL(for: folder) ?? folder.defaultURL(in: dataDirectory)
    }

    public func isCustom(_ folder: SharedFolder) -> Bool {
        customPaths[folder] != nil
    }

    public mutating func setCustomURL(_ url: URL?, for folder: SharedFolder) {
        if let url {
            customPaths[folder] = url.standardizedFileURL.path
        } else {
            customPaths.removeValue(forKey: folder)
        }
    }

    public mutating func resetAll() {
        customPaths.removeAll()
    }

    public var serialized: [String: String] {
        Dictionary(uniqueKeysWithValues: customPaths.map { ($0.key.rawValue, $0.value) })
    }
}

public struct MachaPreferences: Sendable {
    public let startCoreAutomatically: Bool
    public let logMaxBytes: UInt64
    public let logGenerations: Int
    public let sharedFolderOrigins: SharedFolderOrigins
    public let allowHostPowerControl: Bool
    public let bluetoothProxyEnabled: Bool
    public let serialPortConfigurations: [SerialPortConfiguration]

    public static let domain = "app.macha.supervisor"
    public static let sharedFolderOriginsKey = "SharedFolderOrigins"
    public static let allowHostPowerControlKey = "AllowHostPowerControl"
    public static let bluetoothProxyEnabledKey = "BluetoothProxyEnabled"
    public static let serialPortConfigurationsKey = "SerialPortConfigurations"

    public init(defaults: UserDefaults = .standard) throws {
        func invalid(_ key: String) -> RuntimeError {
            .startup("Invalid macHA preference \(key).")
        }
        func integer(_ key: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
            guard let value = defaults.object(forKey: key) else { return fallback }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                CFNumberIsFloatType(number as CFNumber) == false,
                let result = Int(exactly: number.int64Value), range.contains(result)
            else {
                throw invalid(key)
            }
            return result
        }
        func boolean(_ key: String, default fallback: Bool) throws -> Bool {
            guard let value = defaults.object(forKey: key) else { return fallback }
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw invalid(key)
            }
            return number.boolValue
        }
        startCoreAutomatically = try boolean("StartCoreAutomatically", default: true)
        allowHostPowerControl = try boolean(Self.allowHostPowerControlKey, default: false)
        bluetoothProxyEnabled = try boolean(Self.bluetoothProxyEnabledKey, default: false)
        logMaxBytes = UInt64(try integer("LogMaxBytes", default: 1_048_576, range: 1...67_108_864))
        logGenerations = try integer("LogGenerations", default: 3, range: 1...100)
        guard logMaxBytes * UInt64(logGenerations) <= 67_108_864 else {
            throw RuntimeError.startup("LogMaxBytes multiplied by LogGenerations must not exceed 67108864 bytes.")
        }
        if let rawOrigins = defaults.object(forKey: Self.sharedFolderOriginsKey) {
            guard let dictionary = rawOrigins as? [String: Any] else {
                throw invalid(Self.sharedFolderOriginsKey)
            }
            var parsed: [SharedFolder: String] = [:]
            for (rawKey, rawValue) in dictionary {
                guard let folder = SharedFolder(rawValue: rawKey),
                    let path = rawValue as? String,
                    path.hasPrefix("/"),
                    !path.utf8.contains(0)
                else {
                    throw invalid(Self.sharedFolderOriginsKey)
                }
                parsed[folder] = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
            }
            sharedFolderOrigins = SharedFolderOrigins(customPaths: parsed)
        } else {
            sharedFolderOrigins = .default
        }
        if let rawSerialPorts = defaults.object(forKey: Self.serialPortConfigurationsKey) {
            guard let entries = rawSerialPorts as? [[String: Any]] else {
                throw invalid(Self.serialPortConfigurationsKey)
            }
            var parsed: [SerialPortConfiguration] = []
            var seen: Set<String> = []
            for entry in entries {
                guard let path = entry["devicePath"] as? String,
                    SerialPortConfiguration.isValidDevicePath(path),
                    seen.insert(path).inserted
                else {
                    throw invalid(Self.serialPortConfigurationsKey)
                }
                let baudRate: UInt32
                if let rawBaud = entry["baudRate"] {
                    guard let number = rawBaud as? NSNumber,
                        CFGetTypeID(number) != CFBooleanGetTypeID(),
                        CFNumberIsFloatType(number as CFNumber) == false,
                        let parsedRate = UInt32(exactly: number.int64Value),
                        SerialPortConfiguration.isValidBaudRate(parsedRate)
                    else {
                        throw invalid(Self.serialPortConfigurationsKey)
                    }
                    baudRate = parsedRate
                } else {
                    baudRate = SerialPortConfiguration.defaultBaudRate
                }
                parsed.append(SerialPortConfiguration(devicePath: path, baudRate: baudRate))
            }
            serialPortConfigurations = parsed.sorted { $0.devicePath < $1.devicePath }
        } else {
            serialPortConfigurations = []
        }
        let initialValues: [String: Any] = [
            "StartCoreAutomatically": startCoreAutomatically,
            Self.allowHostPowerControlKey: allowHostPowerControl,
            Self.bluetoothProxyEnabledKey: bluetoothProxyEnabled,
            "LogMaxBytes": logMaxBytes,
            "LogGenerations": logGenerations,
        ]
        for (key, value) in initialValues where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
    }

    public static func saveAllowHostPowerControl(
        _ allow: Bool, to defaults: UserDefaults = .standard
    ) {
        defaults.set(allow, forKey: allowHostPowerControlKey)
    }

    public static func saveBluetoothProxyEnabled(
        _ enabled: Bool, to defaults: UserDefaults = .standard
    ) {
        defaults.set(enabled, forKey: bluetoothProxyEnabledKey)
    }

    public static func saveSharedFolderOrigins(
        _ origins: SharedFolderOrigins, to defaults: UserDefaults = .standard
    ) {
        if origins.customPaths.isEmpty {
            defaults.removeObject(forKey: sharedFolderOriginsKey)
        } else {
            defaults.set(origins.serialized, forKey: sharedFolderOriginsKey)
        }
    }

    public static func saveSerialPortConfigurations(
        _ configurations: [SerialPortConfiguration], to defaults: UserDefaults = .standard
    ) {
        let sorted = configurations.sorted { $0.devicePath < $1.devicePath }
        if sorted.isEmpty {
            defaults.removeObject(forKey: serialPortConfigurationsKey)
        } else {
            let serialized: [[String: Any]] = sorted.map {
                ["devicePath": $0.devicePath, "baudRate": Int($0.baudRate)]
            }
            defaults.set(serialized, forKey: serialPortConfigurationsKey)
        }
    }

    @discardableResult
    public static func validateSharedFolderOrigin(_ url: URL, for folder: SharedFolder) throws -> URL {
        let rawPath = url.path
        guard rawPath.hasPrefix("/"), !rawPath.utf8.contains(0) else {
            throw SharedFolderValidationError.relativePath(rawPath)
        }
        let path = url.standardizedFileURL.path
        var linkInfo = stat()
        if lstat(path, &linkInfo) != 0 {
            if errno == ENOENT { throw SharedFolderValidationError.doesNotExist(path) }
            if errno == ENOTDIR { throw SharedFolderValidationError.notADirectory(path) }
            if errno == EACCES { throw SharedFolderValidationError.unreadableOrUnwritable(path) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fileType = linkInfo.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw SharedFolderValidationError.symlinkNotAllowed(path)
        }
        if fileType != S_IFDIR {
            throw SharedFolderValidationError.notADirectory(path)
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw SharedFolderValidationError.symlinkNotAllowed(path) }
            if errno == ENOTDIR { throw SharedFolderValidationError.notADirectory(path) }
            if errno == ENOENT { throw SharedFolderValidationError.doesNotExist(path) }
            if errno == EACCES { throw SharedFolderValidationError.unreadableOrUnwritable(path) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_uid == getuid() else {
            throw SharedFolderValidationError.notOwnedByCurrentUser(path)
        }
        if folder.requiresPrivatePermissions {
            guard info.st_mode & 0o077 == 0 else {
                throw SharedFolderValidationError.insecurePermissions(path, requiresPrivate: true)
            }
        } else {
            guard info.st_mode & 0o022 == 0 else {
                throw SharedFolderValidationError.insecurePermissions(path, requiresPrivate: false)
            }
        }
        guard (info.st_mode & 0o700) == 0o700, access(path, R_OK | W_OK | X_OK) == 0 else {
            throw SharedFolderValidationError.unreadableOrUnwritable(path)
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}
