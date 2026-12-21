import ContainerizationArchive
import ContainerizationEXT4
import Foundation
import SystemPackage
import XCTest

@testable import MachaCore

final class SupervisorAppBackupTests: XCTestCase {
    private func bodyData(of response: SupervisorHTTPResponse) -> Data {
        switch response.body {
        case .data(let data): data
        default: Data()
        }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macha-app-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func populateExt4(at volumeURL: URL, files: [String: String]) async throws {
        let root = try makeTempDir()
        for (path, content) in files {
            let fileURL = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(content.utf8).write(to: fileURL)
        }
        let tempTar = root.deletingLastPathComponent()
            .appendingPathComponent("ext4-seed-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: tempTar) }
        let writer = try ArchiveWriter(configuration: .init(format: .paxRestricted, filter: .none))
        try writer.open(file: tempTar)
        try writer.archiveDirectory(root)
        try writer.finishEncoding()

        try? FileManager.default.removeItem(at: volumeURL)
        let formatter = try EXT4.Formatter(
            FilePath(volumeURL.path),
            minDiskSize: 16 * 1024 * 1024,
            journal: .init(defaultMode: .ordered)
        )
        try await formatter.unpack(source: tempTar, format: .paxRestricted, compression: .none)
        try formatter.close()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: volumeURL.path)
    }

    private func readExt4File(at volumeURL: URL, relativePath: String) throws -> String {
        let scratch = try makeTempDir()
        let exportedTar = scratch.appendingPathComponent("export.tar")
        let extracted = scratch.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(volumeURL.path))
        try reader.export(archive: FilePath(exportedTar.path))
        let archiveReader = try ArchiveReader(format: .paxRestricted, filter: .none, file: exportedTar)
        _ = try archiveReader.extractContents(to: extracted)
        let data = try Data(contentsOf: extracted.appendingPathComponent(relativePath))
        return String(decoding: data, as: UTF8.self)
    }

    func testAppBackupAndRestoreRoundTrip() async throws {
        let root = try makeTempDir()
        let workspace = try makeTempDir()
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let appConfigsDir = root.appendingPathComponent("app_configs", isDirectory: true)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        let stageRoot = root.appendingPathComponent("stage", isDirectory: true)
        for dir in [appsDir, appConfigsDir, configDir, stageRoot] {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }

        let slug = "local_demo"
        let registry = try SupervisorAppRegistry(directory: appsDir)
        let appDataDir = appsDir.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(
            at: appDataDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let volumeURL = appDataDir.appendingPathComponent("data.ext4")
        try await populateExt4(at: volumeURL, files: ["state.txt": "original-ext4-state"])

        let optionsData = Data(#"{"log_level":"info","port":8080}"#.utf8)
        let optionsURL = appDataDir.appendingPathComponent("options.json")
        try optionsData.write(to: optionsURL)

        let publicConfigDir = appConfigsDir.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(
            at: publicConfigDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let publicConfigFile = publicConfigDir.appendingPathComponent("settings.yaml")
        try Data("mode: original\n".utf8).write(to: publicConfigFile)

        let digest = "sha256:" + String(repeating: "a", count: 64)
        let originalRecord = SupervisorAppRecord(
            slug: slug,
            image: "ghcr.io/example/demo:1.2.3",
            imageDigest: digest,
            version: "1.2.3",
            options: optionsData,
            boot: .auto,
            autoUpdate: true,
            watchdog: true,
            state: .stopped
        )
        try await registry.register(originalRecord)

        let descriptor = try SupervisorAppBackup.Descriptor.from(
            record: originalRecord, name: "Demo App",
            appsDirectory: appsDir, appConfigsDirectory: appConfigsDir
        )
        let staged = try SupervisorAppBackup.stage(descriptor, into: stageRoot)

        let backupSlug = "a1b2c3d4"
        let request = SupervisorBackupRequest(
            type: .partial, name: "App Backup",
            password: "secret-password", compressed: true,
            includeHomeAssistant: false, includeDatabase: false,
            folders: [], addons: [slug], background: false,
            locations: [.local], extra: [:], filename: nil
        )
        let archiveRequest = try request.archiveInput(
            slug: backupSlug, date: Date(timeIntervalSince1970: 1_700_000_000),
            resolvedAddons: [.init(slug: slug, name: "Demo App", version: "1.2.3")],
            repositories: ["https://example.com/repo"]
        )

        try await BackupArchiveCreator.createWithTimeout(
            workspace: workspace, source: configDir, ssl: nil, folders: [:],
            addons: [staged], request: archiveRequest, maximumBytes: 64 * 1024 * 1024
        )

        let inspection = try SupervisorBackupMetadataInspector.inspect(
            workspace: workspace, maxArchiveBytes: 64 * 1024 * 1024
        )
        XCTAssertEqual(inspection.metadata.slug, backupSlug)
        XCTAssertEqual(inspection.metadata.addons.count, 1)
        XCTAssertEqual(inspection.metadata.addons[0].slug, slug)
        XCTAssertEqual(inspection.metadata.addons[0].name, "Demo App")
        XCTAssertEqual(inspection.metadata.addons[0].version, "1.2.3")
        XCTAssertEqual(inspection.metadata.repositories, ["https://example.com/repo"])
        XCTAssertNil(inspection.metadata.homeassistant)

        let validated = try await BackupArchiveValidator.validateWithTimeout(
            workspace: workspace, seal: inspection.seal, password: "secret-password",
            maxEntries: 1000, maxBytes: 64 * 1024 * 1024
        )
        XCTAssertEqual(validated.addons, [slug])
        XCTAssertFalse(validated.homeassistantPresent)

        // Mutate live state before restoring
        try await populateExt4(at: volumeURL, files: ["state.txt": "mutated-ext4-state"])
        try Data("mode: mutated\n".utf8).write(to: publicConfigFile)
        let mutatedOptions = Data(#"{"log_level":"debug","port":9999}"#.utf8)
        try mutatedOptions.write(to: optionsURL)
        var mutatedRecord = originalRecord
        mutatedRecord.boot = .manual
        mutatedRecord.autoUpdate = false
        mutatedRecord.watchdog = false
        mutatedRecord.options = mutatedOptions
        try await registry.replace(mutatedRecord)

        // Restore the app from the backup archive
        try await BackupArchiveRestorer.restoreAddonsWithTimeout(
            workspace: workspace, seal: inspection.seal,
            directory: root, addons: [slug], registry: registry,
            password: "secret-password", maxEntries: 1000, maxBytes: 64 * 1024 * 1024
        )

        XCTAssertEqual(try readExt4File(at: volumeURL, relativePath: "state.txt"), "original-ext4-state")
        XCTAssertEqual(try String(contentsOf: publicConfigFile, encoding: .utf8), "mode: original\n")
        let restoredOptions = try JSONSerialization.jsonObject(with: Data(contentsOf: optionsURL)) as? [String: Any]
        XCTAssertEqual(restoredOptions?["log_level"] as? String, "info")
        XCTAssertEqual(restoredOptions?["port"] as? Int, 8080)

        let restoredRecord = try await registry.get(slug)
        XCTAssertEqual(restoredRecord?.boot, .auto)
        XCTAssertEqual(restoredRecord?.autoUpdate, true)
        XCTAssertEqual(restoredRecord?.watchdog, true)
    }

    func testListingExposesAddonsOnV1AndAppsOnV2() async throws {
        let root = try makeTempDir()
        let storage = try SupervisorBackupStorage(directory: root)
        let configDir = root.appendingPathComponent("config", isDirectory: true)
        let appsDir = root.appendingPathComponent("apps", isDirectory: true)
        let appConfigsDir = root.appendingPathComponent("app_configs", isDirectory: true)
        let stageRoot = root.appendingPathComponent("stage", isDirectory: true)
        for dir in [configDir, appsDir, appConfigsDir, stageRoot] {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }

        let slug = "core_mosquitto"
        let record = SupervisorAppRecord(
            slug: slug,
            image: "ghcr.io/ha/mosquitto:6.4.1",
            imageDigest: "sha256:" + String(repeating: "b", count: 64),
            version: "6.4.1",
            options: Data("{}".utf8),
            boot: .auto,
            state: .stopped
        )
        let descriptor = try SupervisorAppBackup.Descriptor.from(
            record: record, name: "Mosquitto broker",
            appsDirectory: appsDir, appConfigsDirectory: appConfigsDir
        )
        let staged = try SupervisorAppBackup.stage(descriptor, into: stageRoot)

        let jobID = UUID()
        let backupSlug = "deadbeef"
        let ws = try await storage.createWorkspace(job: jobID, slug: backupSlug, location: .local)
        let output = ws.appendingPathComponent("output", isDirectory: true)
        let req = SupervisorBackupRequest(
            type: .partial, name: "Mosquitto Backup", password: nil, compressed: false,
            includeHomeAssistant: false, includeDatabase: false,
            folders: [], addons: [slug], background: false, locations: [.local], extra: [:], filename: nil
        )
        let archiveRequest = try req.archiveInput(
            slug: backupSlug, date: Date(timeIntervalSince1970: 1_700_000_000),
            resolvedAddons: [.init(slug: slug, name: "Mosquitto broker", version: "6.4.1")],
            repositories: ["https://example.com/custom"]
        )
        try await BackupArchiveCreator.createWithTimeout(
            workspace: output, source: configDir, ssl: nil, folders: [:],
            addons: [staged], request: archiveRequest, maximumBytes: 16 * 1024 * 1024
        )
        let inspection = try SupervisorBackupMetadataInspector.inspect(
            workspace: output, maxArchiveBytes: 16 * 1024 * 1024
        )
        try await storage.publishInspected(
            job: jobID, provisional: backupSlug, location: .local,
            inspection: inspection, maxArchiveBytes: 16 * 1024 * 1024
        )

        let listing = SupervisorBackupListingEndpoint(storage: storage)

        // V1 list & detail
        let v1List = await listing.response(
            to: SupervisorHTTPRequest(method: "GET", target: "/backups", range: nil, body: Data()), version: .v1
        )
        XCTAssertEqual(v1List.status, 200)
        let v1ListObj = try JSONSerialization.jsonObject(with: bodyData(of: v1List)) as? [String: Any]
        let v1Backups = (v1ListObj?["data"] as? [String: Any])?["backups"] as? [[String: Any]]
        let v1Content = v1Backups?.first?["content"] as? [String: Any]
        XCTAssertEqual(v1Content?["addons"] as? [String], [slug])

        let v1Detail = await listing.response(
            to: SupervisorHTTPRequest(method: "GET", target: "/backups/\(backupSlug)/info", range: nil, body: Data()),
            version: .v1
        )
        XCTAssertEqual(v1Detail.status, 200)
        let v1DetailData =
            (try JSONSerialization.jsonObject(with: bodyData(of: v1Detail)) as? [String: Any])?["data"]
            as? [String: Any]
        let v1Addons = v1DetailData?["addons"] as? [[String: Any]]
        XCTAssertEqual(v1Addons?.first?["slug"] as? String, slug)
        XCTAssertEqual(v1Addons?.first?["name"] as? String, "Mosquitto broker")
        XCTAssertEqual(v1DetailData?["repositories"] as? [String], ["https://example.com/custom"])

        // V2 list & detail
        let v2List = await listing.response(
            to: SupervisorHTTPRequest(method: "GET", target: "/backups", range: nil, body: Data()), version: .v2
        )
        XCTAssertEqual(v2List.status, 200)
        let v2ListObj = try JSONSerialization.jsonObject(with: bodyData(of: v2List)) as? [String: Any]
        let v2Backups = (v2ListObj?["data"] as? [String: Any])?["backups"] as? [[String: Any]]
        let v2Content = v2Backups?.first?["content"] as? [String: Any]
        XCTAssertEqual(v2Content?["apps"] as? [String], [slug])

        let v2Detail = await listing.response(
            to: SupervisorHTTPRequest(method: "GET", target: "/backups/\(backupSlug)/info", range: nil, body: Data()),
            version: .v2
        )
        XCTAssertEqual(v2Detail.status, 200)
        let v2DetailData =
            (try JSONSerialization.jsonObject(with: bodyData(of: v2Detail)) as? [String: Any])?["data"]
            as? [String: Any]
        let v2Apps = v2DetailData?["apps"] as? [[String: Any]]
        XCTAssertEqual(v2Apps?.first?["slug"] as? String, slug)
        XCTAssertEqual(v2DetailData?["repositories"] as? [String], ["https://example.com/custom"])
    }

    func testRequestDecodingSupportsV1AddonsAndV2Apps() throws {
        let v1Decoder = JSONDecoder()
        v1Decoder.userInfo[.supervisorAPIVersion] = SupervisorAPIVersion.v1
        v1Decoder.userInfo[.supervisorBackupType] = SupervisorBackupType.partial

        let v2Decoder = JSONDecoder()
        v2Decoder.userInfo[.supervisorAPIVersion] = SupervisorAPIVersion.v2
        v2Decoder.userInfo[.supervisorBackupType] = SupervisorBackupType.partial

        let v1Backup = try v1Decoder.decode(
            SupervisorBackupRequest.self,
            from: Data(#"{"homeassistant":false,"addons":["core_mosquitto"],"background":false}"#.utf8)
        )
        XCTAssertEqual(v1Backup.addons, ["core_mosquitto"])
        XCTAssertFalse(v1Backup.includeHomeAssistant)

        let v2Backup = try v2Decoder.decode(
            SupervisorBackupRequest.self,
            from: Data(#"{"homeassistant":false,"apps":["core_mosquitto"],"background":false}"#.utf8)
        )
        XCTAssertEqual(v2Backup.addons, ["core_mosquitto"])

        let v1Restore = try v1Decoder.decode(
            SupervisorRestoreRequest.self,
            from: Data(#"{"homeassistant":false,"addons":["core_mosquitto"],"background":false}"#.utf8)
        )
        XCTAssertEqual(v1Restore.addons, ["core_mosquitto"])

        let v2Restore = try v2Decoder.decode(
            SupervisorRestoreRequest.self,
            from: Data(#"{"homeassistant":false,"apps":["core_mosquitto"],"background":false}"#.utf8)
        )
        XCTAssertEqual(v2Restore.addons, ["core_mosquitto"])
    }

    private actor DummyGuest: SupervisorAppGuest {
        func create() async throws {}
        func start() async throws {}
        func wait() async throws -> Int32 { 0 }
        func stop(graceful: Bool) async throws {}
        func address() async throws -> String { "192.0.2.1" }
        func stats() async throws -> SupervisorAppStats { .zero }
        func writeStdin(_ data: Data) async throws {}
    }

    func testPreUpdateBackupRunsAndAbortsOnFailure() async throws {
        let root = try makeTempDir()
        let fixture = root.appendingPathComponent("fixture", isDirectory: true)
        let appSource = fixture.appendingPathComponent("demo", isDirectory: true)
        try FileManager.default.createDirectory(at: appSource, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true
        )
        try Data(
            """
            name: Demo App
            slug: demo
            version: "2.0.0"
            arch:
              - aarch64
            image: ghcr.io/example/demo
            """.utf8
        ).write(to: appSource.appendingPathComponent("config.yaml"))

        let appsEndpoint = try SupervisorAppsEndpoint(directory: root.appendingPathComponent("catalog")) { args in
            if args.first == "clone", let destination = args.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: root.appendingPathComponent("registry", isDirectory: true))
        let appData = try SupervisorAppData(directory: root.appendingPathComponent("data", isDirectory: true))
        let appLogs = try SupervisorAppLogs(directory: root.appendingPathComponent("logs", isDirectory: true))
        let jobsDir = root.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: jobsDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDir)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })

        final class SpyState: @unchecked Sendable {
            var events: [String] = []
        }
        let spy = SpyState()
        let runtime = SupervisorAppRuntime(
            registry: registry,
            data: appData,
            launch: { _, _ in DummyGuest() },
            resolve: { definition in
                spy.events.append("resolve:\(definition.image)")
                return "sha256:" + String(repeating: "c", count: 64)
            },
            report: { _ in }
        )
        try await runtime.activate()
        await appsEndpoint.attach(runtime: runtime, jobs: appJobs, logs: appLogs)

        let installed = SupervisorAppRecord(
            slug: "core_demo",
            image: "ghcr.io/example/demo:1.0.0",
            imageDigest: "sha256:" + String(repeating: "a", count: 64),
            version: "1.0.0",
            options: Data("{}".utf8),
            boot: .manual,
            state: .stopped
        )
        try await registry.register(installed)

        // Without backup handler registered, backup: true returns 503
        let unavailable = await appsEndpoint.response(
            to: SupervisorHTTPRequest(
                method: "POST", target: "/addons/core_demo/update",
                range: nil, body: Data(#"{"backup":true}"#.utf8)
            ))
        XCTAssertEqual(unavailable.status, 503)

        // Failing backup handler aborts the update
        struct BackupBoom: Error {}
        appsEndpoint.setPreUpdateBackup { slug, version in
            spy.events.append("backup-fail:\(slug):\(version)")
            throw BackupBoom()
        }
        let failed = await appsEndpoint.response(
            to: SupervisorHTTPRequest(
                method: "POST", target: "/addons/core_demo/update",
                range: nil, body: Data(#"{"backup":true}"#.utf8)
            ))
        XCTAssertEqual(failed.status, 500)
        XCTAssertEqual(spy.events, ["backup-fail:core_demo:1.0.0"])
        let afterFail = try await registry.get("core_demo")
        XCTAssertEqual(afterFail?.version, "1.0.0")

        // Succeeding backup handler runs before update
        spy.events.removeAll()
        appsEndpoint.setPreUpdateBackup { slug, version in
            spy.events.append("backup-ok:\(slug):\(version)")
        }
        let succeeded = await appsEndpoint.response(
            to: SupervisorHTTPRequest(
                method: "POST", target: "/addons/core_demo/update",
                range: nil, body: Data(#"{"backup":true}"#.utf8)
            ))
        XCTAssertEqual(succeeded.status, 200)
        XCTAssertEqual(spy.events, ["backup-ok:core_demo:1.0.0", "resolve:ghcr.io/example/demo:2.0.0"])
        let afterSuccess = try await registry.get("core_demo")
        XCTAssertEqual(afterSuccess?.version, "2.0.0")
    }
}
