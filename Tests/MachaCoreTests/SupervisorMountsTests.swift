import Foundation
import os
import XCTest
@testable import MachaCore

final class SupervisorMountsTests: XCTestCase {
    private final class MockMountDriver: SupervisorMountDriver, @unchecked Sendable {
        struct State {
            var mounted: Set<String> = []
            var mountCalls: [String] = []
            var unmountCalls: [String] = []
            var failMountFor: Set<String> = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func setFailMount(_ name: String, fail: Bool) {
            state.withLock {
                if fail {
                    $0.failMountFor.insert(name)
                } else {
                    $0.failMountFor.remove(name)
                }
            }
        }

        func mountCalls() -> [String] {
            state.withLock(\.mountCalls)
        }

        func unmountCalls() -> [String] {
            state.withLock(\.unmountCalls)
        }

        func mount(_ mount: SupervisorMount, at mountPoint: URL) async throws {
            let shouldFail = state.withLock { s -> Bool in
                s.mountCalls.append(mount.name)
                return s.failMountFor.contains(mount.name)
            }
            if shouldFail {
                throw SupervisorMountsError.mountFailed("Simulated mount failure for \(mount.name)")
            }
            try FileManager.default.createDirectory(
                at: mountPoint, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            state.withLock { _ = $0.mounted.insert(mountPoint.standardizedFileURL.path) }
        }

        func unmount(at mountPoint: URL) async throws {
            state.withLock { s in
                s.unmountCalls.append(mountPoint.lastPathComponent)
                s.mounted.remove(mountPoint.standardizedFileURL.path)
            }
        }

        func isMounted(at mountPoint: URL) async -> Bool {
            state.withLock { $0.mounted.contains(mountPoint.standardizedFileURL.path) }
        }
    }

    func testMountCRUDReloadOptionsAndPasswordRedaction() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let driver = MockMountDriver()
        let endpoint = try SupervisorMountsEndpoint(directory: dir, driver: driver)

        // Initial GET /mounts
        let initial = await endpoint.response(to: request("GET", "/mounts"))
        XCTAssertEqual(initial.status, 200)
        let initialData = try parseData(initial)
        XCTAssertEqual((initialData["mounts"] as? [[String: Any]])?.count, 0)
        XCTAssertTrue(initialData["default_backup_mount"] is NSNull)

        // POST /mounts (CIFS backup mount with password)
        let cifsBody = """
        {
            "name": "nas_backup",
            "type": "cifs",
            "usage": "backup",
            "server": "192.168.1.50",
            "share": "ha_backups",
            "username": "ha",
            "password": "super-secret-password"
        }
        """
        let createCifs = await endpoint.response(to: request("POST", "/mounts", body: cifsBody))
        XCTAssertEqual(createCifs.status, 200)
        XCTAssertEqual(driver.mountCalls(), ["nas_backup"])

        // Duplicate name rejected
        let dup = await endpoint.response(to: request("POST", "/mounts", body: cifsBody))
        XCTAssertEqual(dup.status, 409)

        // POST /mounts (NFS media mount)
        let nfsBody = """
        {
            "name": "media_nfs",
            "type": "nfs",
            "usage": "media",
            "server": "nas.local",
            "path": "/export/media"
        }
        """
        let createNfs = await endpoint.response(to: request("POST", "/mounts", body: nfsBody))
        XCTAssertEqual(createNfs.status, 200)

        // GET /mounts verifies active state & password redaction
        let list = await endpoint.response(to: request("GET", "/mounts"))
        XCTAssertEqual(list.status, 200)
        let listData = try parseData(list)
        let mounts = try XCTUnwrap(listData["mounts"] as? [[String: Any]])
        XCTAssertEqual(mounts.count, 2)
        let nas = try XCTUnwrap(mounts.first(where: { $0["name"] as? String == "nas_backup" }))
        XCTAssertEqual(nas["state"] as? String, "active")
        XCTAssertEqual(nas["type"] as? String, "cifs")
        XCTAssertEqual(nas["usage"] as? String, "backup")
        XCTAssertEqual(nas["server"] as? String, "192.168.1.50")
        XCTAssertEqual(nas["share"] as? String, "ha_backups")
        XCTAssertNil(nas["password"], "Password must never be exposed in GET /mounts")

        // POST /mounts/options sets default_backup_mount
        let setDefault = await endpoint.response(
            to: request("POST", "/mounts/options", body: #"{"default_backup_mount":"nas_backup"}"#)
        )
        XCTAssertEqual(setDefault.status, 200)
        let defaultMount = await endpoint.currentDefaultBackupMount()
        XCTAssertEqual(defaultMount, "nas_backup")

        // Setting default_backup_mount to non-backup mount fails
        let badDefault = await endpoint.response(
            to: request("POST", "/mounts/options", body: #"{"default_backup_mount":"media_nfs"}"#)
        )
        XCTAssertEqual(badDefault.status, 400)

        // PUT /mounts/nas_backup updates server & remounts
        let updateBody = """
        {
            "type": "cifs",
            "usage": "backup",
            "server": "192.168.1.51",
            "share": "ha_backups"
        }
        """
        let update = await endpoint.response(to: request("PUT", "/mounts/nas_backup", body: updateBody))
        XCTAssertEqual(update.status, 200)
        XCTAssertEqual(driver.unmountCalls().last, "nas_backup")
        XCTAssertEqual(driver.mountCalls().last, "nas_backup")

        // POST /mounts/nas_backup/reload remounts
        let reload = await endpoint.response(to: request("POST", "/mounts/nas_backup/reload"))
        XCTAssertEqual(reload.status, 200)

        // Reload with simulated failure returns 500 and marks mount failed
        driver.setFailMount("nas_backup", fail: true)
        let failedReload = await endpoint.response(to: request("POST", "/mounts/nas_backup/reload"))
        XCTAssertEqual(failedReload.status, 500)
        let afterFail = await endpoint.response(to: request("GET", "/mounts"))
        let failedMounts = try XCTUnwrap(try parseData(afterFail)["mounts"] as? [[String: Any]])
        let failedNas = try XCTUnwrap(failedMounts.first(where: { $0["name"] as? String == "nas_backup" }))
        XCTAssertEqual(failedNas["state"] as? String, "failed")
        let unavailableURL = await endpoint.backupMountURL(named: "nas_backup")
        XCTAssertNil(unavailableURL)

        // Persistence across restart
        let reloadedEndpoint = try SupervisorMountsEndpoint(directory: dir, driver: driver)
        let persistedDefault = await reloadedEndpoint.currentDefaultBackupMount()
        XCTAssertEqual(persistedDefault, "nas_backup")

        // DELETE /mounts/nas_backup removes mount and clears default_backup_mount
        let del = await endpoint.response(to: request("DELETE", "/mounts/nas_backup"))
        XCTAssertEqual(del.status, 200)
        let clearedDefault = await endpoint.currentDefaultBackupMount()
        XCTAssertNil(clearedDefault)

        // DELETE unknown mount -> 404
        let delMissing = await endpoint.response(to: request("DELETE", "/mounts/does_not_exist"))
        XCTAssertEqual(delMissing.status, 404)
    }

    func testMountValidationRejectsInvalidPayloads() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let endpoint = try SupervisorMountsEndpoint(directory: dir, driver: MockMountDriver())

        for invalidBody in [
            // Invalid mount name (contains slash / hyphen)
            #"{"name":"bad-name","type":"cifs","usage":"backup","server":"nas","share":"s"}"#,
            // CIFS missing share
            #"{"name":"ok_name","type":"cifs","usage":"backup","server":"nas"}"#,
            // NFS missing path
            #"{"name":"ok_name","type":"nfs","usage":"backup","server":"nas"}"#,
            // NFS relative path
            #"{"name":"ok_name","type":"nfs","usage":"backup","server":"nas","path":"relative/path"}"#,
            // Unknown type
            #"{"name":"ok_name","type":"smb","usage":"backup","server":"nas","share":"s"}"#,
            // Unknown usage
            #"{"name":"ok_name","type":"cifs","usage":"other","server":"nas","share":"s"}"#
        ] {
            let response = await endpoint.response(to: request("POST", "/mounts", body: invalidBody))
            XCTAssertEqual(response.status, 400, "Expected 400 for \(invalidBody)")
        }
    }

    func testMultiLocationBackupStorageListingDownloadAndDeleteWithMount() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(
            at: backupsDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let driver = MockMountDriver()
        let mounts = try SupervisorMountsEndpoint(directory: dir, driver: driver)
        let createResp = await mounts.response(to: request("POST", "/mounts", body: """
        {"name":"nas_backup","type":"cifs","usage":"backup","server":"nas.local","share":"backups"}
        """))
        XCTAssertEqual(createResp.status, 200)

        let storage = try SupervisorBackupStorage(directory: backupsDir)
        await storage.attachMounts(mounts)

        // Default backup location is .local until default_backup_mount is set
        let beforeDefault = await storage.defaultBackupLocation()
        XCTAssertEqual(beforeDefault, .local)
        _ = await mounts.response(to: request("POST", "/mounts/options", body: #"{"default_backup_mount":"nas_backup"}"#))
        let afterDefault = await storage.defaultBackupLocation()
        XCTAssertEqual(afterDefault, .mount("nas_backup"))

        // Create a real backup archive and publish to .local, then copy to .mount("nas_backup")
        let slug = "ab12cd34"
        let configDir = dir.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(
            at: configDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data("homeassistant:\n".utf8).write(to: configDir.appendingPathComponent("configuration.yaml"))

        let jobID = UUID()
        let workspace = try await storage.createWorkspace(job: jobID, slug: slug, location: .local)
        let output = workspace.appendingPathComponent("output", isDirectory: true)
        let archiveRequest = try SupervisorBackupRequest(
            type: .partial, name: "Multi Backup", compressed: true,
            includeHomeAssistant: true, folders: [], addons: []
        ).archiveInput(slug: slug, date: Date())
        try await BackupArchiveCreator.createWithTimeout(
            workspace: output, source: configDir, ssl: nil, folders: [:],
            addons: [], request: archiveRequest, maximumBytes: 64 * 1024 * 1024
        )
        let inspection = try SupervisorBackupMetadataInspector.inspect(
            workspace: output, maxArchiveBytes: 64 * 1024 * 1024
        )
        try await storage.publishInspected(
            job: jobID, provisional: slug, location: .local,
            inspection: inspection, maxArchiveBytes: 64 * 1024 * 1024
        )
        try await storage.copyBackup(
            slug: slug, from: .local, to: [.mount("nas_backup")],
            maxArchiveBytes: 64 * 1024 * 1024
        )

        // Listing reports both .local (null) and "nas_backup"
        let listing = SupervisorBackupListingEndpoint(storage: storage)
        let infoResp = await listing.response(to: request("GET", "/backups/\(slug)/info"))
        XCTAssertEqual(infoResp.status, 200)
        let infoData = try parseData(infoResp)
        let locations = try XCTUnwrap(infoData["locations"] as? [Any])
        XCTAssertEqual(locations.count, 2)
        XCTAssertTrue(locations[0] is NSNull)
        XCTAssertEqual(locations[1] as? String, "nas_backup")
        let locationAttrs = try XCTUnwrap(infoData["location_attributes"] as? [String: Any])
        XCTAssertNotNil(locationAttrs[".local"])
        XCTAssertNotNil(locationAttrs["nas_backup"])

        // Download from explicit ?location=nas_backup succeeds
        let download = SupervisorBackupDownloadEndpoint(storage: storage)
        let dlResp = await download.response(to: request("GET", "/backups/\(slug)/download?location=nas_backup"))
        XCTAssertEqual(dlResp.status, 200)
        var downloadedBytes = 0
        if case .stream(let stream) = dlResp.body {
            for try await chunk in stream { downloadedBytes += chunk.count }
        } else if case .data(let data) = dlResp.body {
            downloadedBytes = data.count
        }
        XCTAssertGreaterThan(downloadedBytes, 0)

        // Delete only from .local; backup remains downloadable via fallback from nas_backup!
        try await storage.delete(slug: slug, locations: [.local])
        let fallbackResp = await download.response(to: request("GET", "/backups/\(slug)/download"))
        XCTAssertEqual(fallbackResp.status, 200)

        // Delete from all remaining locations removes mount copy too
        try await storage.delete(slug: slug, locations: nil)
        let missingResp = await download.response(to: request("GET", "/backups/\(slug)/download"))
        XCTAssertEqual(missingResp.status, 404)
    }

    func testRouterDispatchesV1AndV2MountEndpoints() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(
            at: backupsDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let log = try SupervisorLog(directory: logsDir, maxBytes: 1024, generations: 1)
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: backupsDir)
        let mounts = try SupervisorMountsEndpoint(directory: dir, driver: MockMountDriver())

        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: log),
            jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage),
            mounts: mounts
        )

        let v1 = await router.response(to: request("GET", "/mounts"))
        XCTAssertEqual(v1.status, 200)
        let v2 = await router.response(to: request("GET", "/v2/mounts"))
        XCTAssertEqual(v2.status, 200)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("macha-mounts-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }

    private func request(_ method: String, _ target: String, body: String = "") -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: method, target: target, range: nil, body: Data(body.utf8))
    }

    private func parseData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let data) = response.body else {
            XCTFail("Expected data body")
            return [:]
        }
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["result"] as? String, "ok")
        return try XCTUnwrap(obj["data"] as? [String: Any])
    }
}
