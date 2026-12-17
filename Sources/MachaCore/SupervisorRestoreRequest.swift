import Foundation

struct SupervisorRestoreRequest: Decodable, Sendable {
    let password: String?
    let restoreSSL: Bool
    let location: SupervisorBackupLocation

    private enum CodingKeys: String, CodingKey {
        case password, background, location, addons, folders, homeassistant
    }

    init(from decoder: any Decoder) throws {
        let allKeys = try decoder.container(keyedBy: Key.self)
        guard allKeys.allKeys.allSatisfy({ CodingKeys(rawValue: $0.stringValue) != nil }) else {
            throw SupervisorBackupRequestError.unsupported
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decodeIfPresent(Bool.self, forKey: .homeassistant) == true,
              try values.decodeIfPresent(Bool.self, forKey: .background) == true else {
            throw SupervisorBackupRequestError.unsupported
        }
        if let addons = try values.decodeIfPresent([String].self, forKey: .addons), !addons.isEmpty {
            throw SupervisorBackupRequestError.unsupported
        }
        let folders = try values.decodeIfPresent([String].self, forKey: .folders) ?? []
        guard folders.isEmpty || folders == ["ssl"] else {
            throw SupervisorBackupRequestError.unsupported
        }
        password = try values.decodeIfPresent(String.self, forKey: .password)
        restoreSSL = !folders.isEmpty
        location = try values.decodeIfPresent(SupervisorBackupLocation.self, forKey: .location) ?? .local
    }

    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue; intValue = nil }
        init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
    }
}
