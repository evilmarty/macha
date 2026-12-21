import Foundation
import XCTest

@testable import MachaCore

final class SupervisorFullAndFolderBackupTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macha-full-folder-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    func testFullBackupAndRestoreCoversAllFiveSharedFolders() throws {
        let sourceRoot = try makePrivateDir("source")
        let config = try makePrivateDir("source/config")
        try Data("homeassistant: {}\n".utf8).write(to: config.appendingPathComponent("configuration.yaml"))
        try Data("db".utf8).write(to: config.appendingPathComponent("home-assistant_v2.db"))

        var folderMap: [SupervisorBackupFolder: URL] = [:]
        for folder in SupervisorBackupFolder.allCases {
            let dir = try folder.ensureDirectory(in: sourceRoot)
            folderMap[folder] = dir
            try Data("content-\(folder.rawValue)".utf8)
                .write(to: dir.appendingPathComponent("marker.txt"))
        }

        let workspace = try makePrivateDir("workspace")
        let decoder = JSONDecoder()
        decoder.userInfo[.supervisorBackupType] = SupervisorBackupType.full
        let request = try decoder.decode(SupervisorBackupRequest.self, from: Data(#"{"name":"Full Test"}"#.utf8))
        let input = try request.archiveInput(slug: "f1111234", date: Date(timeIntervalSince1970: 1_700_000_000))

        try BackupArchiveCreator.create(
            workspace: workspace, source: config, folders: folderMap,
            request: input, maximumBytes: 10_000_000
        )

        let inspected = try SupervisorBackupMetadataInspector.inspect(workspace: workspace, maxArchiveBytes: 10_000_000)
        XCTAssertEqual(inspected.metadata.type, "full")
        XCTAssertTrue(inspected.metadata.compressed)
        XCTAssertNotNil(inspected.metadata.homeassistant)
        XCTAssertEqual(Set(inspected.metadata.folders), Set(SupervisorBackupFolder.allCases.map(\.rawValue)))

        let validated = try BackupArchiveValidator.validate(
            workspace: workspace, seal: inspected.seal, password: nil, maxEntries: 1_000, maxBytes: 10_000_000
        )
        XCTAssertTrue(validated.homeassistantPresent)
        XCTAssertTrue(validated.databasePresent)
        XCTAssertEqual(validated.folders, Set(SupervisorBackupFolder.allCases))

        // Restore all folders into a fresh target root.
        let targetRoot = try makePrivateDir("target")
        try BackupArchiveRestorer.restoreFolders(
            workspace: workspace, seal: inspected.seal,
            directory: targetRoot, folders: Set(SupervisorBackupFolder.allCases),
            password: nil, maxEntries: 1_000, maxBytes: 10_000_000
        )
        for folder in SupervisorBackupFolder.allCases {
            let restored = try String(
                contentsOf: folder.url(in: targetRoot).appendingPathComponent("marker.txt"),
                encoding: .utf8
            )
            XCTAssertEqual(restored, "content-\(folder.rawValue)")
        }
        // Verify addon_configs maps to host app_configs directory.
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: targetRoot.appendingPathComponent("app_configs/marker.txt").path
            ))
    }

    func testUncompressedBackupPlainAndEncrypted() throws {
        let sourceRoot = try makePrivateDir("uncomp-source")
        let config = try makePrivateDir("uncomp-source/config")
        try Data("uncompressed-config".utf8).write(to: config.appendingPathComponent("configuration.yaml"))
        let share = try SupervisorBackupFolder.share.ensureDirectory(in: sourceRoot)
        try Data("shared-file".utf8).write(to: share.appendingPathComponent("hello.txt"))

        for (label, password) in [("plain", nil as String?), ("encrypted", "secret-passphrase")] {
            let workspace = try makePrivateDir("uncomp-ws-\(label)")
            let passwordField = password.map { #","password":"\#($0)""# } ?? ""
            let json = """
                {"name":"Uncompressed \(label)","compressed":false,"homeassistant":true,
                 "folders":["share"]\(passwordField)}
                """
            let request = try JSONDecoder().decode(SupervisorBackupRequest.self, from: Data(json.utf8))
            let input = try request.archiveInput(slug: "a0c12345", date: Date(timeIntervalSince1970: 1_700_000_000))
            try BackupArchiveCreator.create(
                workspace: workspace, source: config, folders: [.share: share],
                request: input, maximumBytes: 10_000_000
            )

            let inspected = try SupervisorBackupMetadataInspector.inspect(
                workspace: workspace, maxArchiveBytes: 10_000_000)
            XCTAssertFalse(inspected.metadata.compressed)
            XCTAssertEqual(inspected.metadata.protected, password != nil)

            let validated = try BackupArchiveValidator.validate(
                workspace: workspace, seal: inspected.seal, password: password, maxEntries: 1_000, maxBytes: 10_000_000
            )
            XCTAssertTrue(validated.homeassistantPresent)
            XCTAssertEqual(validated.folders, [.share])

            let targetRoot = try makePrivateDir("uncomp-target-\(label)")
            try BackupArchiveRestorer.restoreFolders(
                workspace: workspace, seal: inspected.seal,
                directory: targetRoot, folders: [.share],
                password: password, maxEntries: 1_000, maxBytes: 10_000_000
            )
            let restored = try String(
                contentsOf: targetRoot.appendingPathComponent("share/hello.txt"),
                encoding: .utf8
            )
            XCTAssertEqual(restored, "shared-file")
        }
    }

    func testFolderOnlyPartialBackupAndListingWithoutHomeAssistant() async throws {
        let sourceRoot = try makePrivateDir("folder-only-source")
        let config = try makePrivateDir("folder-only-source/config")
        try Data("should-not-be-archived".utf8).write(to: config.appendingPathComponent("configuration.yaml"))
        let share = try SupervisorBackupFolder.share.ensureDirectory(in: sourceRoot)
        try Data("share-v1".utf8).write(to: share.appendingPathComponent("note.txt"))
        let appConfigs = try SupervisorBackupFolder.addonConfigs.ensureDirectory(in: sourceRoot)
        try Data("app-cfg-v1".utf8).write(to: appConfigs.appendingPathComponent("cfg.yaml"))

        let workspace = try makePrivateDir("folder-only-ws")
        let request = try JSONDecoder().decode(
            SupervisorBackupRequest.self,
            from: Data(#"{"name":"Folders Only","homeassistant":false,"folders":["share","addon_configs"]}"#.utf8)
        )
        let input = try request.archiveInput(slug: "f01d1234", date: Date(timeIntervalSince1970: 1_700_000_000))
        try BackupArchiveCreator.create(
            workspace: workspace, source: config,
            folders: [.share: share, .addonConfigs: appConfigs],
            request: input, maximumBytes: 10_000_000
        )

        let inspected = try SupervisorBackupMetadataInspector.inspect(workspace: workspace, maxArchiveBytes: 10_000_000)
        XCTAssertNil(inspected.metadata.homeassistant)
        XCTAssertEqual(Set(inspected.metadata.folders), ["share", "addon_configs"])

        let validated = try BackupArchiveValidator.validate(
            workspace: workspace, seal: inspected.seal, password: nil, maxEntries: 1_000, maxBytes: 10_000_000
        )
        XCTAssertFalse(validated.homeassistantPresent)
        XCTAssertFalse(validated.databasePresent)
        XCTAssertEqual(validated.folders, [.share, .addonConfigs])

        // Publish into storage and verify GET /backups/{slug}/info reports homeassistant: false.
        let storageRoot = try makePrivateDir("folder-only-storage")
        let storage = try SupervisorBackupStorage(directory: storageRoot)
        let jobID = UUID()
        let ws = try await storage.createWorkspace(job: jobID, slug: "f01d1234")
        let outDir = ws.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let stagedArchive = outDir.appendingPathComponent("archive.tar")
        try FileManager.default.copyItem(
            at: workspace.appendingPathComponent("archive.tar"),
            to: stagedArchive
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stagedArchive.path)
        let stagedInspection = try SupervisorBackupMetadataInspector.inspect(
            workspace: outDir, maxArchiveBytes: 10_000_000
        )
        try await storage.publishInspected(
            job: jobID, provisional: "f01d1234", location: .local,
            inspection: stagedInspection, maxArchiveBytes: 10_000_000
        )

        let listing = SupervisorBackupListingEndpoint(storage: storage)
        let infoResp = await listing.response(
            to: SupervisorHTTPRequest(
                method: "GET", target: "/backups/f01d1234/info", range: nil, body: Data()
            ))
        XCTAssertEqual(infoResp.status, 200)
        guard case .data(let body) = infoResp.body else { return XCTFail("Expected JSON") }
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let data = try XCTUnwrap(json["data"] as? [String: Any])
        XCTAssertTrue(data["homeassistant"] is NSNull)
        XCTAssertEqual(Set(data["folders"] as? [String] ?? []), ["share", "addon_configs"])

        let listResp = await listing.response(
            to: SupervisorHTTPRequest(
                method: "GET", target: "/backups", range: nil, body: Data()
            ))
        guard case .data(let listBody) = listResp.body else { return XCTFail("Expected JSON") }
        let listJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: listBody) as? [String: Any])
        let backups = try XCTUnwrap((listJSON["data"] as? [String: Any])?["backups"] as? [[String: Any]])
        let content = try XCTUnwrap(backups.first?["content"] as? [String: Any])
        XCTAssertEqual(content["homeassistant"] as? Bool, false)
        XCTAssertEqual(Set(content["folders"] as? [String] ?? []), ["share", "addon_configs"])
    }

    func testRouterDispatchesFullBackupAndRestoreOnV1AndV2() async throws {
        actor Seen {
            var value = ""
            func set(_ newValue: String) { value = newValue }
        }
        let logDir = try makePrivateDir("router-logs")
        let jobDir = try makePrivateDir("router-jobs")
        let backupDir = try makePrivateDir("router-backups")
        let storage = try SupervisorBackupStorage(directory: backupDir)
        let jobs = try SupervisorJobs(directory: jobDir)
        let completedBackupJob = SupervisorJob(
            id: UUID(), kind: .backup, created: Date(), version: 1,
            state: .succeeded, reference: "abcd1234", error: nil
        )
        let completedRestoreJob = SupervisorJob(
            id: UUID(), kind: .restore, created: Date(), version: 1,
            state: .succeeded, reference: nil, error: nil
        )
        for (target, expected) in [
            ("/backups/new/full", "create:full"),
            ("/v2/backups/new/full", "create:full"),
            ("/backups/abcd1234/restore/full", "restore:abcd1234:full"),
            ("/v2/backups/abcd1234/restore/full", "restore:abcd1234:full"),
        ] {
            let seen = Seen()
            let router = SupervisorRouter(
                logs: SupervisorLogEndpoint(log: try SupervisorLog(directory: logDir)),
                jobs: SupervisorJobEndpoint(jobs: jobs),
                downloads: SupervisorBackupDownloadEndpoint(storage: storage),
                createBackup: SupervisorBackupCreateEndpoint { options in
                    await seen.set("create:\(options.type.rawValue)")
                    return completedBackupJob
                },
                restoreBackup: SupervisorBackupRestoreEndpoint { slug, options in
                    await seen.set("restore:\(slug):\(options.type.rawValue)")
                    return completedRestoreJob
                }
            )
            let response = await router.response(
                to: SupervisorHTTPRequest(
                    method: "POST", target: target, range: nil, body: Data()
                ))
            XCTAssertEqual(response.status, 200)
            let recorded = await seen.value
            XCTAssertEqual(recorded, expected)
        }
    }

    private func makePrivateDir(_ relative: String) throws -> URL {
        let dir = root.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        return dir
    }
}
