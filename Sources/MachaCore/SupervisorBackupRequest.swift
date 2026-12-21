import Foundation

extension CodingUserInfoKey {
    static let supervisorAPIVersion = CodingUserInfoKey(rawValue: "supervisorAPIVersion")!
}

enum SupervisorBackupRequestError: Error {
    case invalid
    case unsupported
}

enum SupervisorBackupLocation: Hashable, Codable, Sendable {
    case local
    case cloud
    case mount(String)

    var rawValue: String {
        switch self {
        case .local: ".local"
        case .cloud: ".cloud_backup"
        case .mount(let name): name
        }
    }

    init?(rawValue: String) {
        self.init(apiValue: rawValue)
    }

    init?(apiValue: String?) {
        switch apiValue {
        case nil, "", ".local":
            self = .local
        case ".cloud_backup":
            self = .cloud
        case let name? where SupervisorMount.validName(name):
            self = .mount(name)
        default:
            return nil
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .local
            return
        }
        let raw = try container.decode(String.self)
        guard let location = SupervisorBackupLocation(apiValue: raw) else {
            throw SupervisorBackupRequestError.unsupported
        }
        self = location
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static func decodeSingleIfPresent<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) throws -> SupervisorBackupLocation? {
        guard container.contains(key) else { return nil }
        if try container.decodeNil(forKey: key) {
            return .local
        }
        let raw = try container.decode(String.self, forKey: key)
        guard let location = SupervisorBackupLocation(apiValue: raw) else {
            throw SupervisorBackupRequestError.unsupported
        }
        return location
    }

    static func decodeListIfPresent<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) throws -> [SupervisorBackupLocation]? {
        guard container.contains(key) else { return nil }
        if try container.decodeNil(forKey: key) {
            return [.local]
        }
        if let raw = try? container.decode(String.self, forKey: key) {
            guard let location = SupervisorBackupLocation(apiValue: raw) else {
                throw SupervisorBackupRequestError.unsupported
            }
            return [location]
        }
        let rawList = try container.decode([String?].self, forKey: key)
        guard !rawList.isEmpty else {
            throw SupervisorBackupRequestError.invalid
        }
        var result: [SupervisorBackupLocation] = []
        for item in rawList {
            guard let location = SupervisorBackupLocation(apiValue: item) else {
                throw SupervisorBackupRequestError.unsupported
            }
            if !result.contains(location) {
                result.append(location)
            }
        }
        return result
    }
}

enum SupervisorBackupExtraValue: Codable, Equatable, Sendable {
    case string(String)
    case boolean(Bool)
    case integer(Int64)
    case number(Double)
    case array([SupervisorBackupExtraValue])
    case object([String: SupervisorBackupExtraValue])
    case null

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .boolean(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([SupervisorBackupExtraValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: SupervisorBackupExtraValue].self) {
            self = .object(value)
        } else {
            throw SupervisorBackupRequestError.invalid
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .boolean(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var jsonObject: Any {
        switch self {
        case .string(let value): value
        case .boolean(let value): value
        case .integer(let value): value
        case .number(let value): value
        case .array(let value): value.map(\.jsonObject)
        case .object(let value): value.mapValues(\.jsonObject)
        case .null: NSNull()
        }
    }
}

struct SupervisorBackupRequest: Decodable, Sendable {
    struct ArchiveAddon: Encodable, Equatable, Sendable {
        let slug: String
        let name: String
        let version: String
    }

    let type: SupervisorBackupType
    let name: String
    let password: String?
    let compressed: Bool
    let includeHomeAssistant: Bool
    let includeDatabase: Bool
    let folders: [SupervisorBackupFolder]
    let addons: [String]
    let includeAllAddons: Bool
    let background: Bool
    let locations: [SupervisorBackupLocation]
    let locationExplicit: Bool
    let extra: [String: SupervisorBackupExtraValue]
    let filename: String?

    var includeSSL: Bool { folders.contains(.ssl) }

    init(
        type: SupervisorBackupType = .partial,
        name: String = "Backup",
        password: String? = nil,
        compressed: Bool = true,
        includeHomeAssistant: Bool = true,
        includeDatabase: Bool = true,
        folders: [SupervisorBackupFolder] = [],
        addons: [String] = [],
        includeAllAddons: Bool = false,
        background: Bool = false,
        locations: [SupervisorBackupLocation] = [.local],
        locationExplicit: Bool = false,
        extra: [String: SupervisorBackupExtraValue] = [:],
        filename: String? = nil
    ) {
        self.type = type
        self.name = name
        self.password = password
        self.compressed = compressed
        self.includeHomeAssistant = includeHomeAssistant
        self.includeDatabase = includeDatabase
        self.folders = folders
        self.addons = addons
        self.includeAllAddons = includeAllAddons
        self.background = background
        self.locations = locations
        self.locationExplicit = locationExplicit
        self.extra = extra
        self.filename = filename
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case name, password, compressed, location, background, extra, filename
        case homeassistant, folders, addons, apps
        case excludeDatabase = "homeassistant_exclude_database"
    }

    init(from decoder: any Decoder) throws {
        let version = (decoder.userInfo[.supervisorAPIVersion] as? SupervisorAPIVersion) ?? .v1
        let backupType = (decoder.userInfo[.supervisorBackupType] as? SupervisorBackupType) ?? .partial
        let disallowedKey = version == .v2 ? CodingKeys.addons.rawValue : CodingKeys.apps.rawValue
        let partialOnlyKeys: Set<String> = [
            CodingKeys.homeassistant.rawValue,
            CodingKeys.folders.rawValue,
            CodingKeys.addons.rawValue,
            CodingKeys.apps.rawValue,
        ]
        let allKeys = try decoder.container(keyedBy: AnyKey.self)
        guard
            allKeys.allKeys.allSatisfy({ key in
                CodingKeys(rawValue: key.stringValue) != nil
                    && key.stringValue != disallowedKey
                    && (backupType == .partial || !partialOnlyKeys.contains(key.stringValue))
            })
        else {
            throw SupervisorBackupRequestError.unsupported
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = try values.decodeIfPresent(String.self, forKey: .name)
        let name: String
        if let decodedName, !decodedName.isEmpty {
            guard decodedName.utf8.count <= 1024 else {
                throw SupervisorBackupRequestError.invalid
            }
            name = decodedName
        } else {
            name = "Backup"
        }
        let compressed = try values.decodeIfPresent(Bool.self, forKey: .compressed) ?? true
        let background = try values.decodeIfPresent(Bool.self, forKey: .background) ?? false
        let includeHomeAssistant: Bool
        let folders: [SupervisorBackupFolder]
        let addons: [String]
        let includeAllAddons: Bool
        if backupType == .full {
            includeHomeAssistant = true
            folders = SupervisorBackupFolder.allCases
            addons = []
            includeAllAddons = true
        } else {
            var homeassistant = try values.decodeIfPresent(Bool.self, forKey: .homeassistant) ?? false
            let rawFolders = try values.decodeIfPresent([String].self, forKey: .folders) ?? []
            var parsedFolders: [SupervisorBackupFolder] = []
            for rawFolder in rawFolders {
                if rawFolder == "homeassistant" {
                    homeassistant = true
                } else if let folder = SupervisorBackupFolder(rawValue: rawFolder) {
                    if !parsedFolders.contains(folder) {
                        parsedFolders.append(folder)
                    }
                } else {
                    throw SupervisorBackupRequestError.unsupported
                }
            }
            let appsKey: CodingKeys = version == .v2 ? .apps : .addons
            var parsedAddons: [String] = []
            var allAddons = false
            if values.contains(appsKey), !(try values.decodeNil(forKey: appsKey)) {
                if let flag = try? values.decode(String.self, forKey: appsKey) {
                    guard flag == "ALL" else {
                        throw SupervisorBackupRequestError.invalid
                    }
                    allAddons = true
                } else {
                    let rawAddons = try values.decode([String].self, forKey: appsKey)
                    for slug in rawAddons {
                        guard SupervisorAppRecord.validSlug(slug) else {
                            throw SupervisorBackupRequestError.invalid
                        }
                        if !parsedAddons.contains(slug) {
                            parsedAddons.append(slug)
                        }
                    }
                }
            }
            guard homeassistant || !parsedFolders.isEmpty || allAddons || !parsedAddons.isEmpty else {
                throw SupervisorBackupRequestError.unsupported
            }
            includeHomeAssistant = homeassistant
            folders = parsedFolders
            addons = parsedAddons
            includeAllAddons = allAddons
        }
        let parsedLocations = try SupervisorBackupLocation.decodeListIfPresent(from: values, forKey: .location)
        let locations = parsedLocations ?? [.local]
        let locationExplicit = parsedLocations != nil
        guard !locations.isEmpty else {
            throw SupervisorBackupRequestError.invalid
        }
        self.type = backupType
        self.name = name
        self.password = try values.decodeIfPresent(String.self, forKey: .password)
        self.compressed = compressed
        self.includeHomeAssistant = includeHomeAssistant
        self.includeDatabase = !(try values.decodeIfPresent(Bool.self, forKey: .excludeDatabase) ?? false)
        self.folders = folders
        self.addons = addons
        self.includeAllAddons = includeAllAddons
        self.background = background
        self.locations = locations
        self.locationExplicit = locationExplicit
        self.extra = try values.decodeIfPresent([String: SupervisorBackupExtraValue].self, forKey: .extra) ?? [:]
        self.filename = try values.decodeIfPresent(String.self, forKey: .filename)
    }

    func archiveInput(
        slug: String,
        date: Date,
        resolvedAddons: [ArchiveAddon] = [],
        repositories: [String] = []
    ) throws -> Data {
        try JSONEncoder().encode(
            ArchiveInput(
                name: name, slug: slug, date: date.ISO8601Format(), extra: extra,
                password: password, type: type.rawValue, compressed: compressed,
                includeHomeAssistant: includeHomeAssistant, includeDatabase: includeDatabase,
                folders: folders.map(\.rawValue),
                addons: resolvedAddons,
                repositories: repositories
            ))
    }

    private struct ArchiveInput: Encodable {
        let name: String
        let slug: String
        let date: String
        let extra: [String: SupervisorBackupExtraValue]
        let password: String?
        let type: String
        let compressed: Bool
        let includeHomeAssistant: Bool
        let includeDatabase: Bool
        let folders: [String]
        let addons: [ArchiveAddon]
        let repositories: [String]

        private enum CodingKeys: String, CodingKey {
            case name, slug, date, extra, password, type, compressed, folders, addons, repositories
            case includeHomeAssistant = "include_homeassistant"
            case includeDatabase = "include_database"
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(slug, forKey: .slug)
            try container.encode(date, forKey: .date)
            try container.encode(extra, forKey: .extra)
            try container.encode(password, forKey: .password)
            try container.encode(type, forKey: .type)
            try container.encode(compressed, forKey: .compressed)
            try container.encode(includeHomeAssistant, forKey: .includeHomeAssistant)
            try container.encode(includeDatabase, forKey: .includeDatabase)
            try container.encode(folders, forKey: .folders)
            if !addons.isEmpty {
                try container.encode(addons, forKey: .addons)
            }
            if !repositories.isEmpty {
                try container.encode(repositories, forKey: .repositories)
            }
        }
    }
}

private struct AnyKey: CodingKey {
    let stringValue: String
    let intValue: Int?
    init?(stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }
    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}
