import Foundation

struct SupervisorRestoreRequest: Decodable, Sendable {
    let type: SupervisorBackupType
    let password: String?
    let restoreHomeAssistant: Bool
    let folders: [SupervisorBackupFolder]
    let addons: [String]
    let background: Bool
    let location: SupervisorBackupLocation

    var restoreSSL: Bool { type == .full || folders.contains(.ssl) }

    private enum CodingKeys: String, CodingKey {
        case password, background, location, addons, apps, folders, homeassistant
    }

    init(from decoder: any Decoder) throws {
        let version = (decoder.userInfo[.supervisorAPIVersion] as? SupervisorAPIVersion) ?? .v1
        let restoreType = (decoder.userInfo[.supervisorBackupType] as? SupervisorBackupType) ?? .partial
        let disallowedKey = version == .v2 ? CodingKeys.addons.rawValue : CodingKeys.apps.rawValue
        let partialOnlyKeys: Set<String> = [
            CodingKeys.homeassistant.rawValue,
            CodingKeys.folders.rawValue,
            CodingKeys.addons.rawValue,
            CodingKeys.apps.rawValue,
        ]
        let allKeys = try decoder.container(keyedBy: Key.self)
        guard
            allKeys.allKeys.allSatisfy({ key in
                CodingKeys(rawValue: key.stringValue) != nil
                    && key.stringValue != disallowedKey
                    && (restoreType == .partial || !partialOnlyKeys.contains(key.stringValue))
            })
        else {
            throw SupervisorBackupRequestError.unsupported
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if restoreType == .full {
            restoreHomeAssistant = true
            folders = []
            addons = []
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
            let rawAddons = try values.decodeIfPresent([String].self, forKey: appsKey) ?? []
            var parsedAddons: [String] = []
            for slug in rawAddons {
                guard SupervisorAppRecord.validSlug(slug) else {
                    throw SupervisorBackupRequestError.invalid
                }
                if !parsedAddons.contains(slug) {
                    parsedAddons.append(slug)
                }
            }
            guard homeassistant || !parsedFolders.isEmpty || !parsedAddons.isEmpty else {
                throw SupervisorBackupRequestError.unsupported
            }
            restoreHomeAssistant = homeassistant
            folders = parsedFolders
            addons = parsedAddons
        }
        type = restoreType
        password = try values.decodeIfPresent(String.self, forKey: .password)
        background = try values.decodeIfPresent(Bool.self, forKey: .background) ?? false
        location = try SupervisorBackupLocation.decodeSingleIfPresent(from: values, forKey: .location) ?? .local
    }

    private struct Key: CodingKey {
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
}
