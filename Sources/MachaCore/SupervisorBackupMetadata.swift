import Containerization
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

    let slug: String
    let name: String
    let date: String
    let type: String
    let compressed: Bool
    let protected: Bool
    let folders: [String]
    let homeassistant: HomeAssistant

    static func compatible(_ first: Data, _ second: Data) throws -> Bool {
        let decoder = JSONDecoder()
        let left = try decoder.decode(Self.self, from: first)
        let right = try decoder.decode(Self.self, from: second)
        guard let leftDocument = try JSONSerialization.jsonObject(with: first) as? [String: Any],
              let rightDocument = try JSONSerialization.jsonObject(with: second) as? [String: Any] else {
            throw SupervisorBackupStorageError.invalidManifest
        }
        guard left.slug == right.slug, left.name == right.name, left.date == right.date,
              left.type == right.type, left.compressed == right.compressed,
              left.homeassistant.version == right.homeassistant.version,
              left.homeassistant.excludeDatabase == right.homeassistant.excludeDatabase,
              left.folders == right.folders else { return false }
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

    static func inspect(
        image: Image, snapshots: SnapshotManager, kernel: Kernel, initfs: Mount,
        runs: URL, workspace: URL, maxArchiveBytes: UInt64, errors: any Writer
    ) async throws -> Result {
        let before = try SupervisorRestorePipeline.seal(workspace, maximumBytes: maxArchiveBytes)
        let output = ArchiveHelper.ValidationOutput(maximumSize: 512 * 1024)
        try await IsolatedBackupHelper.run(
            .metadata, image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
            runs: runs, workspace: workspace, source: nil, request: Data(), output: output, errors: errors
        )
        guard try SupervisorRestorePipeline.seal(workspace, maximumBytes: maxArchiveBytes) == before else {
            throw Error.changedArchive
        }
        let document = output.data()
        return Result(metadata: try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document),
                      document: document, seal: before)
    }
}
