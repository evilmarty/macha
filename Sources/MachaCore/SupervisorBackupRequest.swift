import Foundation

extension CodingUserInfoKey {
    static let supervisorAPIVersion = CodingUserInfoKey(rawValue: "supervisorAPIVersion")!
}

enum SupervisorBackupRequestError: Error {
    case invalid
    case unsupported
}

enum SupervisorBackupLocation: String, Codable, Sendable {
    case local = ".local"
    case cloud = ".cloud_backup"

    init?(apiValue: String?) {
        switch apiValue {
        case nil, "", ".local":
            self = .local
        case ".cloud_backup":
            self = .cloud
        default:
            return nil
        }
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
    let name: String
    let password: String?
    let includeDatabase: Bool
    let includeSSL: Bool
    let background: Bool
    let locations: [SupervisorBackupLocation]
    let extra: [String: SupervisorBackupExtraValue]
    let filename: String?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case name, password, compressed, location, background, extra, filename
        case homeassistant, folders, addons, apps
        case excludeDatabase = "homeassistant_exclude_database"
    }

    init(from decoder: any Decoder) throws {
        let version = (decoder.userInfo[.supervisorAPIVersion] as? SupervisorAPIVersion) ?? .v1
        let disallowedKey = version == .v2 ? CodingKeys.addons.rawValue : CodingKeys.apps.rawValue
        let allKeys = try decoder.container(keyedBy: AnyKey.self)
        guard allKeys.allKeys.allSatisfy({
            CodingKeys(rawValue: $0.stringValue) != nil && $0.stringValue != disallowedKey
        }) else {
            throw SupervisorBackupRequestError.unsupported
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = try values.decodeIfPresent(String.self, forKey: .name)
        let name: String
        if let decodedName {
            guard !decodedName.isEmpty, decodedName.utf8.count <= 1024 else {
                throw SupervisorBackupRequestError.invalid
            }
            name = decodedName
        } else {
            name = "Backup"
        }
        let compressed = try values.decodeIfPresent(Bool.self, forKey: .compressed) ?? true
        guard compressed else { throw SupervisorBackupRequestError.unsupported }
        let background = try values.decodeIfPresent(Bool.self, forKey: .background) ?? false
        var homeassistant = try values.decodeIfPresent(Bool.self, forKey: .homeassistant) ?? false
        let rawFolders = try values.decodeIfPresent([String].self, forKey: .folders) ?? []
        var folders: [String] = []
        for folder in rawFolders {
            if folder == "homeassistant" {
                homeassistant = true
            } else if !folders.contains(folder) {
                folders.append(folder)
            }
        }
        guard homeassistant else { throw SupervisorBackupRequestError.unsupported }
        guard folders.isEmpty || folders == ["ssl"] else { throw SupervisorBackupRequestError.unsupported }
        let appsKey: CodingKeys = version == .v2 ? .apps : .addons
        if let apps = try values.decodeIfPresent([String].self, forKey: appsKey), !apps.isEmpty {
            throw SupervisorBackupRequestError.unsupported
        }
        let locations = try SupervisorBackupLocation.decodeListIfPresent(from: values, forKey: .location) ?? [.local]
        guard locations.count == 1, let location = locations.first else {
            throw SupervisorBackupRequestError.unsupported
        }
        self.name = name
        self.password = try values.decodeIfPresent(String.self, forKey: .password)
        self.includeDatabase = !(try values.decodeIfPresent(Bool.self, forKey: .excludeDatabase) ?? false)
        self.includeSSL = folders.contains("ssl")
        self.background = background
        self.locations = [location]
        self.extra = try values.decodeIfPresent([String: SupervisorBackupExtraValue].self, forKey: .extra) ?? [:]
        self.filename = try values.decodeIfPresent(String.self, forKey: .filename)
    }

    func archiveInput(slug: String, date: Date) throws -> Data {
        try JSONEncoder().encode(ArchiveInput(
            name: name, slug: slug, date: date.ISO8601Format(), extra: extra,
            password: password, includeDatabase: includeDatabase, includeSSL: includeSSL
        ))
    }

    private struct ArchiveInput: Encodable {
        let name: String
        let slug: String
        let date: String
        let extra: [String: SupervisorBackupExtraValue]
        let password: String?
        let includeDatabase: Bool
        let includeSSL: Bool

        private enum CodingKeys: String, CodingKey {
            case name, slug, date, extra, password
            case includeDatabase = "include_database"
            case includeSSL = "include_ssl"
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(slug, forKey: .slug)
            try container.encode(date, forKey: .date)
            try container.encode(extra, forKey: .extra)
            try container.encode(password, forKey: .password)
            try container.encode(includeDatabase, forKey: .includeDatabase)
            try container.encode(includeSSL, forKey: .includeSSL)
        }
    }
}

private struct AnyKey: CodingKey {
    let stringValue: String
    let intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; intValue = nil }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}
