import Foundation

struct SupervisorBackupMetadata: Decodable, Sendable {
    struct HomeAssistant: Decodable, Sendable {
        let version: String
        let excludeDatabase: Bool?

        enum CodingKeys: String, CodingKey {
            case version
            case excludeDatabase = "exclude_database"
        }
    }

    struct Addon: Codable, Equatable, Sendable {
        let slug: String
        let name: String
        let version: String
        let size: Double?
    }

    let slug: String
    let name: String
    let date: String
    let type: String
    let compressed: Bool
    let protected: Bool
    let folders: [String]
    let addons: [Addon]
    let repositories: [String]
    let homeassistant: HomeAssistant?

    private enum CodingKeys: String, CodingKey {
        case slug, name, date, type, compressed, protected, folders, addons, repositories, homeassistant
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        slug = try container.decode(String.self, forKey: .slug)
        name = try container.decode(String.self, forKey: .name)
        date = try container.decode(String.self, forKey: .date)
        type = try container.decode(String.self, forKey: .type)
        compressed = try container.decode(Bool.self, forKey: .compressed)
        protected = try container.decode(Bool.self, forKey: .protected)
        folders = try container.decodeIfPresent([String].self, forKey: .folders) ?? []
        addons = try container.decodeIfPresent([Addon].self, forKey: .addons) ?? []
        repositories = try container.decodeIfPresent([String].self, forKey: .repositories) ?? []
        homeassistant = try container.decodeIfPresent(HomeAssistant.self, forKey: .homeassistant)
    }

    static func compatible(_ first: Data, _ second: Data) throws -> Bool {
        let decoder = JSONDecoder()
        let left = try decoder.decode(Self.self, from: first)
        let right = try decoder.decode(Self.self, from: second)
        guard let leftDocument = try JSONSerialization.jsonObject(with: first) as? [String: Any],
            let rightDocument = try JSONSerialization.jsonObject(with: second) as? [String: Any]
        else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        guard left.slug == right.slug, left.name == right.name, left.date == right.date,
            left.type == right.type, left.compressed == right.compressed,
            left.homeassistant?.version == right.homeassistant?.version,
            left.homeassistant?.excludeDatabase == right.homeassistant?.excludeDatabase,
            left.folders == right.folders,
            left.addons == right.addons,
            left.repositories == right.repositories
        else { return false }
        return NSDictionary(dictionary: ["value": leftDocument["extra"] ?? NSNull()])
            .isEqual(to: ["value": rightDocument["extra"] ?? NSNull()])
    }
}

enum SupervisorBackupMetadataInspector {
    struct Result: Sendable {
        let metadata: SupervisorBackupMetadata
        let document: Data
        let seal: SupervisorRestorePipeline.Seal
    }

    enum Error: Swift.Error {
        case changedArchive
    }

    static func inspect(workspace: URL, maxArchiveBytes: UInt64) throws -> Result {
        let before = try SupervisorRestorePipeline.seal(workspace, maximumBytes: maxArchiveBytes)
        let document = try BackupMetadataReader.read(workspace: workspace, seal: before)
        guard try SupervisorRestorePipeline.seal(workspace, maximumBytes: maxArchiveBytes) == before else {
            throw Error.changedArchive
        }
        return Result(
            metadata: try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document),
            document: document, seal: before)
    }
}
