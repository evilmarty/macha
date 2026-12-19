import Foundation

struct SupervisorRestoreRequest: Decodable, Sendable {
    let password: String?
    let restoreSSL: Bool
    let background: Bool
    let location: SupervisorBackupLocation

    private enum CodingKeys: String, CodingKey {
        case password, background, location, addons, apps, folders, homeassistant
    }

    init(from decoder: any Decoder) throws {
        let version = (decoder.userInfo[.supervisorAPIVersion] as? SupervisorAPIVersion) ?? .v1
        let disallowedKey = version == .v2 ? CodingKeys.addons.rawValue : CodingKeys.apps.rawValue
        let allKeys = try decoder.container(keyedBy: Key.self)
        guard allKeys.allKeys.allSatisfy({
            CodingKeys(rawValue: $0.stringValue) != nil && $0.stringValue != disallowedKey
        }) else {
            throw SupervisorBackupRequestError.unsupported
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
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
        guard homeassistant else {
            throw SupervisorBackupRequestError.unsupported
        }
        let appsKey: CodingKeys = version == .v2 ? .apps : .addons
        if let apps = try values.decodeIfPresent([String].self, forKey: appsKey), !apps.isEmpty {
            throw SupervisorBackupRequestError.unsupported
        }
        guard folders.isEmpty || folders == ["ssl"] else {
            throw SupervisorBackupRequestError.unsupported
        }
        password = try values.decodeIfPresent(String.self, forKey: .password)
        restoreSSL = folders.contains("ssl")
        background = try values.decodeIfPresent(Bool.self, forKey: .background) ?? false
        location = try SupervisorBackupLocation.decodeSingleIfPresent(from: values, forKey: .location) ?? .local
    }

    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue; intValue = nil }
        init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
    }
}
