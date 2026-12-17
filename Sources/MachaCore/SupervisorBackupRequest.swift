import Foundation

enum SupervisorBackupRequestError: Error {
    case invalid
    case unsupported
}

enum SupervisorBackupLocation: String, Codable, Sendable {
    case local = ".local"
    case cloud = ".cloud_backup"
}

enum SupervisorBackupExtraValue: Codable, Equatable, Sendable {
    case string(String)
    case boolean(Bool)

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .boolean(value)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .boolean(let value): try container.encode(value)
        }
    }
}

struct SupervisorBackupRequest: Decodable, Sendable {
    let name: String
    let password: String?
    let includeDatabase: Bool
    let locations: [SupervisorBackupLocation]
    let extra: [String: SupervisorBackupExtraValue]
    let filename: String?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case name, password, compressed, location, background, extra, filename
        case homeassistant, folders, addons
        case excludeDatabase = "homeassistant_exclude_database"
    }

    init(from decoder: any Decoder) throws {
        let allKeys = try decoder.container(keyedBy: AnyKey.self)
        guard allKeys.allKeys.allSatisfy({ CodingKeys(rawValue: $0.stringValue) != nil }) else {
            throw SupervisorBackupRequestError.unsupported
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let name = try values.decodeIfPresent(String.self, forKey: .name), !name.isEmpty,
              name.utf8.count <= 1024 else { throw SupervisorBackupRequestError.invalid }
        guard try values.decodeIfPresent(Bool.self, forKey: .homeassistant) == true,
              try values.decodeIfPresent(Bool.self, forKey: .background) == true,
              try values.decodeIfPresent(Bool.self, forKey: .compressed) == true else {
            throw SupervisorBackupRequestError.unsupported
        }
        let folders = try values.decodeIfPresent([String].self, forKey: .folders) ?? []
        guard folders == ["ssl"] else { throw SupervisorBackupRequestError.unsupported }
        if let addons = try values.decodeIfPresent([String].self, forKey: .addons), !addons.isEmpty {
            throw SupervisorBackupRequestError.unsupported
        }
        let locations = try values.decode([SupervisorBackupLocation].self, forKey: .location)
        guard locations.count == 1, let location = locations.first else {
            throw SupervisorBackupRequestError.unsupported
        }
        self.name = name
        self.password = try values.decodeIfPresent(String.self, forKey: .password)
        self.includeDatabase = !(try values.decodeIfPresent(Bool.self, forKey: .excludeDatabase) ?? false)
        self.locations = [location]
        self.extra = try values.decodeIfPresent([String: SupervisorBackupExtraValue].self, forKey: .extra) ?? [:]
        self.filename = try values.decodeIfPresent(String.self, forKey: .filename)
    }

    func archiveInput(slug: String, date: Date) throws -> Data {
        try JSONEncoder().encode(ArchiveInput(
            name: name, slug: slug, date: date.ISO8601Format(), extra: extra,
            password: password, includeDatabase: includeDatabase
        ))
    }

    private struct ArchiveInput: Encodable {
        let name: String
        let slug: String
        let date: String
        let extra: [String: SupervisorBackupExtraValue]
        let password: String?
        let includeDatabase: Bool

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
            try container.encode(true, forKey: .includeSSL)
        }
    }
}

private struct AnyKey: CodingKey {
    let stringValue: String
    let intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; intValue = nil }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}
