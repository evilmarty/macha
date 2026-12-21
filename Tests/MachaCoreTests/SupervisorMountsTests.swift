import Foundation
import XCTest
import os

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
            #"{"name":"ok_name","type":"cifs","usage":"other","server":"nas","share":"s"}"#,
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
        let createResp = await mounts.response(
            to: request(
                "POST", "/mounts",
                body: """
                    {"name":"nas_backup","type":"cifs","usage":"backup","server":"nas.local","share":"backups"}
                    """))
        XCTAssertEqual(createResp.status, 200)

        let storage = try SupervisorBackupStorage(directory: backupsDir)
        await storage.attachMounts(mounts)

        // Default backup location is .local until default_backup_mount is set
        let beforeDefault = await storage.defaultBackupLocation()
        XCTAssertEqual(beforeDefault, .local)
        _ = await mounts.response(
            to: request("POST", "/mounts/options", body: #"{"default_backup_mount":"nas_backup"}"#))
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

    func testDiskMountCRUDValidationDisconnectReloadAndBackupURL() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let externalVolume = dir.appendingPathComponent("EXTERNAL", isDirectory: true)
        let readOnlyVolume = dir.appendingPathComponent("READONLY", isDirectory: true)
        try FileManager.default.createDirectory(at: externalVolume, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: readOnlyVolume, withIntermediateDirectories: true)

        let rwPartition = HostDiskPartition(
            device: "/dev/disk4s1",
            uuid: "fad7dcfe-2082-4326-855c-2807358b90d4",
            label: "EXTERNAL",
            filesystem: "apfs",
            size: 5_000_000_000_000,
            readOnly: false,
            mountable: true,
            mountURL: externalVolume
        )
        let roPartition = HostDiskPartition(
            device: "/dev/disk5s1",
            uuid: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            label: "READONLY",
            filesystem: "exfat",
            size: 1_000_000_000_000,
            readOnly: true,
            mountable: true,
            mountURL: readOnlyVolume
        )
        let makeDisks: @Sendable (Bool) -> [HostDisk] = { includeRW in
            var disks: [HostDisk] = []
            if includeRW {
                disks.append(
                    HostDisk(
                        name: "SanDisk Extreme SSD", vendor: "SanDisk", model: "Extreme SSD",
                        serial: "123", size: 5_000_000_000_000, id: "disk4", devPath: "/dev/disk4",
                        connectionBus: "usb", removable: true, ejectable: true, partitions: [rwPartition]
                    ))
            }
            disks.append(
                HostDisk(
                    name: "SD Card", vendor: "Apple", model: "SD Card",
                    serial: "456", size: 1_000_000_000_000, id: "disk5", devPath: "/dev/disk5",
                    connectionBus: "sdio", removable: true, ejectable: true, partitions: [roPartition]
                ))
            return disks
        }

        let connected = OSAllocatedUnfairLock(initialState: true)
        let driver = MockMountDriver()
        let endpoint = try SupervisorMountsEndpoint(
            directory: dir,
            driver: driver,
            discoverDisks: { makeDisks(connected.withLock { $0 }) }
        )

        // Create disk mount by device
        let createBackup = await endpoint.response(
            to: request(
                "POST", "/mounts",
                body: """
                    {"name":"EXTERNAL","type":"disk","usage":"backup","device":"/dev/disk4s1"}
                    """))
        XCTAssertEqual(createBackup.status, 200)
        XCTAssertTrue(driver.mountCalls().isEmpty, "Disk mounts must not invoke network mount driver")

        // Claimed UUIDs includes the mounted partition
        let claimed = await endpoint.claimedDiskUUIDs()
        XCTAssertEqual(claimed, ["fad7dcfe-2082-4326-855c-2807358b90d4"])

        // Duplicate UUID rejected with 409
        let dupUUID = await endpoint.response(
            to: request(
                "POST", "/mounts",
                body: """
                    {"name":"EXTERNAL_2","type":"disk","usage":"media","uuid":"FAD7DCFE-2082-4326-855C-2807358B90D4"}
                    """))
        XCTAssertEqual(dupUUID.status, 409)

        // Mismatched device + uuid rejected with 400
        let mismatch = await endpoint.response(
            to: request(
                "POST", "/mounts",
                body: """
                    {"name":"MISMATCH","type":"disk","usage":"media","device":"/dev/disk4s1","uuid":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"}
                    """))
        XCTAssertEqual(mismatch.status, 400)

        // Read-only disk rejected for backup usage, accepted for media (forced read_only: true)
        let roBackup = await endpoint.response(
            to: request(
                "POST", "/mounts",
                body: """
                    {"name":"RO_BACKUP","type":"disk","usage":"backup","device":"/dev/disk5s1"}
                    """))
        XCTAssertEqual(roBackup.status, 400)

        let roMedia = await endpoint.response(
            to: request(
                "POST", "/mounts",
                body: """
                    {"name":"RO_MEDIA","type":"disk","usage":"media","uuid":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"}
                    """))
        XCTAssertEqual(roMedia.status, 200)

        // GET /mounts reports uuid, filesystem, user_path, read_only, and active state
        let listData = try parseData(await endpoint.response(to: request("GET", "/mounts")))
        let mounts = try XCTUnwrap(listData["mounts"] as? [[String: Any]])
        XCTAssertEqual(mounts.count, 2)
        let ext = try XCTUnwrap(mounts.first(where: { $0["name"] as? String == "EXTERNAL" }))
        XCTAssertEqual(ext["type"] as? String, "disk")
        XCTAssertEqual(ext["usage"] as? String, "backup")
        XCTAssertEqual(ext["uuid"] as? String, "fad7dcfe-2082-4326-855c-2807358b90d4")
        XCTAssertEqual(ext["filesystem"] as? String, "apfs")
        XCTAssertEqual(ext["state"] as? String, "active")
        XCTAssertTrue(ext["user_path"] is NSNull)
        XCTAssertNil(ext["server"])

        let media = try XCTUnwrap(mounts.first(where: { $0["name"] as? String == "RO_MEDIA" }))
        XCTAssertEqual(media["user_path"] as? String, "/media/RO_MEDIA")
        XCTAssertEqual(media["read_only"] as? Bool, true)

        // Backup URL and mountStatus resolve directly to the external macOS volume
        let backupURL = await endpoint.backupMountURL(named: "EXTERNAL")
        XCTAssertEqual(backupURL, externalVolume)
        let status = await endpoint.mountStatus(named: "EXTERNAL")
        XCTAssertEqual(status?.url, externalVolume)
        XCTAssertEqual(status?.mounted, true)

        // Simulate disconnecting EXTERNAL -> inactive state, reload fails, backupMountURL is nil
        connected.withLock { $0 = false }
        let disconnectedList = try parseData(await endpoint.response(to: request("GET", "/mounts")))
        let disconnectedMounts = try XCTUnwrap(disconnectedList["mounts"] as? [[String: Any]])
        let extDisconnected = try XCTUnwrap(disconnectedMounts.first(where: { $0["name"] as? String == "EXTERNAL" }))
        XCTAssertEqual(extDisconnected["state"] as? String, "inactive")
        let disconnectedBackup = await endpoint.backupMountURL(named: "EXTERNAL")
        XCTAssertNil(disconnectedBackup)

        let reloadFail = await endpoint.response(to: request("POST", "/mounts/EXTERNAL/reload"))
        XCTAssertEqual(reloadFail.status, 500)

        // Reconnect and reload -> active again
        connected.withLock { $0 = true }
        let reloadOK = await endpoint.response(to: request("POST", "/mounts/EXTERNAL/reload"))
        XCTAssertEqual(reloadOK.status, 200)

        // PUT updates usage from backup to share, preserving UUID and updating user_path
        let putShare = await endpoint.response(
            to: request(
                "PUT", "/mounts/EXTERNAL",
                body: """
                    {"name":"EXTERNAL","type":"disk","usage":"share","uuid":"fad7dcfe-2082-4326-855c-2807358b90d4","read_only":true}
                    """))
        XCTAssertEqual(putShare.status, 200)
        let afterPut = try parseData(await endpoint.response(to: request("GET", "/mounts")))
        let afterPutMounts = try XCTUnwrap(afterPut["mounts"] as? [[String: Any]])
        let extShare = try XCTUnwrap(afterPutMounts.first(where: { $0["name"] as? String == "EXTERNAL" }))
        XCTAssertEqual(extShare["usage"] as? String, "share")
        XCTAssertEqual(extShare["user_path"] as? String, "/share/EXTERNAL")
        XCTAssertEqual(extShare["read_only"] as? Bool, true)

        // Persisted across reload
        let reloadedEndpoint = try SupervisorMountsEndpoint(
            directory: dir,
            driver: driver,
            discoverDisks: { makeDisks(true) }
        )
        let reloadedClaimed = await reloadedEndpoint.claimedDiskUUIDs()
        XCTAssertEqual(reloadedClaimed, [rwPartition.uuid, roPartition.uuid])

        // DELETE removes mount record without deleting the external volume directory
        let del = await reloadedEndpoint.response(to: request("DELETE", "/mounts/EXTERNAL"))
        XCTAssertEqual(del.status, 200)
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalVolume.path))
        XCTAssertTrue(driver.unmountCalls().isEmpty)
    }

    func testActiveSharedMountsAndSharedMountChangeNotifications() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mediaVol = dir.appendingPathComponent("vol-media", isDirectory: true)
        let shareVol = dir.appendingPathComponent("vol-share", isDirectory: true)
        let backupVol = dir.appendingPathComponent("vol-backup", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaVol, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shareVol, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backupVol, withIntermediateDirectories: true)

        let mediaPartition = HostDiskPartition(
            device: "/dev/disk4s1", uuid: "MEDIA-UUID-1111", label: "MediaDrive",
            filesystem: "exfat", size: 1000, readOnly: false, mountable: true, mountURL: mediaVol
        )
        let sharePartition = HostDiskPartition(
            device: "/dev/disk5s1", uuid: "SHARE-UUID-2222", label: "ShareDrive",
            filesystem: "apfs", size: 1000, readOnly: true, mountable: true, mountURL: shareVol
        )
        let backupPartition = HostDiskPartition(
            device: "/dev/disk6s1", uuid: "BACKUP-UUID-3333", label: "BackupDrive",
            filesystem: "apfs", size: 1000, readOnly: false, mountable: true, mountURL: backupVol
        )
        let connectedDisks = OSAllocatedUnfairLock<[HostDisk]>(initialState: [
            HostDisk(
                name: "Media", vendor: "Test", model: "M", serial: "1", size: 1000,
                id: "disk4", devPath: "/dev/disk4", connectionBus: "usb",
                removable: true, ejectable: true, partitions: [mediaPartition]),
            HostDisk(
                name: "Share", vendor: "Test", model: "S", serial: "2", size: 1000,
                id: "disk5", devPath: "/dev/disk5", connectionBus: "usb",
                removable: true, ejectable: true, partitions: [sharePartition]),
            HostDisk(
                name: "Backup", vendor: "Test", model: "B", serial: "3", size: 1000,
                id: "disk6", devPath: "/dev/disk6", connectionBus: "usb",
                removable: true, ejectable: true, partitions: [backupPartition]),
        ])
        let notifications = OSAllocatedUnfairLock<[Set<SupervisorMount.Usage>]>(initialState: [])

        let endpoint = try SupervisorMountsEndpoint(
            directory: dir,
            driver: MockMountDriver(),
            discoverDisks: { connectedDisks.withLock { $0 } },
            onSharedMountChange: { usages in
                notifications.withLock { $0.append(usages) }
            }
        )

        // Backup mount does not trigger shared mount notifications
        let backupRes = await endpoint.response(
            to: request(
                "POST", "/mounts",
                body: #"{"name":"BACKUP_EXT","type":"disk","usage":"backup","device":"/dev/disk6s1"}"#
            ))
        XCTAssertEqual(backupRes.status, 200)
        XCTAssertTrue(notifications.withLock { $0 }.isEmpty)

        // Media & share mounts trigger notifications and appear in activeSharedMounts
        let mediaRes = await endpoint.response(
            to: request(
                "POST", "/mounts",
                body: #"{"name":"MEDIA_EXT","type":"disk","usage":"media","device":"/dev/disk4s1"}"#
            ))
        XCTAssertEqual(mediaRes.status, 200)
        let shareRes = await endpoint.response(
            to: request(
                "POST", "/mounts",
                body: #"{"name":"SHARE_EXT","type":"disk","usage":"share","device":"/dev/disk5s1"}"#
            ))
        XCTAssertEqual(shareRes.status, 200)
        XCTAssertEqual(notifications.withLock { $0 }, [[.media], [.share]])

        let activeMedia = await endpoint.activeSharedMounts(for: .media)
        XCTAssertEqual(
            activeMedia,
            [
                .init(name: "MEDIA_EXT", usage: .media, url: mediaVol, readOnly: false)
            ])
        let activeShare = await endpoint.activeSharedMounts(for: .share)
        XCTAssertEqual(
            activeShare,
            [
                .init(name: "SHARE_EXT", usage: .share, url: shareVol, readOnly: true)
            ])

        // Disconnecting the media disk skips it from activeSharedMounts
        connectedDisks.withLock { $0 = [] }
        let disconnectedMedia = await endpoint.activeSharedMounts(for: .media)
        XCTAssertTrue(disconnectedMedia.isEmpty)

        // Deleting media mount removes empty nested mountpoint and triggers notification
        let mediaParent = try SupervisorSharedFolders.prepare(.media, in: dir)
        try SupervisorSharedFolders.prepareNestedMountpoint(name: "MEDIA_EXT", in: mediaParent)
        let mountpoint = mediaParent.appendingPathComponent("MEDIA_EXT", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mountpoint.path))

        let delRes = await endpoint.response(to: request("DELETE", "/mounts/MEDIA_EXT"))
        XCTAssertEqual(delRes.status, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mountpoint.path))
        XCTAssertEqual(notifications.withLock { $0 }, [[.media], [.share], [.media]])

        // Deleting share mount preserves non-empty nested mountpoint
        let shareParent = try SupervisorSharedFolders.prepare(.share, in: dir)
        try SupervisorSharedFolders.prepareNestedMountpoint(name: "SHARE_EXT", in: shareParent)
        let shareMountpoint = shareParent.appendingPathComponent("SHARE_EXT", isDirectory: true)
        try Data("keep".utf8).write(to: shareMountpoint.appendingPathComponent("file.txt"))
        let delShareRes = await endpoint.response(to: request("DELETE", "/mounts/SHARE_EXT"))
        XCTAssertEqual(delShareRes.status, 200)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shareMountpoint.path))
    }

    func testAcceptsEmptyJSONObjectBodyForListReloadAndDelete() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vol = dir.appendingPathComponent("vol", isDirectory: true)
        try FileManager.default.createDirectory(at: vol, withIntermediateDirectories: true)
        let partition = HostDiskPartition(
            device: "/dev/disk4s1", uuid: "EMPTY-BODY-UUID", label: "Drive",
            filesystem: "apfs", size: 1000, readOnly: false, mountable: true, mountURL: vol
        )
        let disk = HostDisk(
            name: "Drive", vendor: "Test", model: "D", serial: "1", size: 1000,
            id: "disk4", devPath: "/dev/disk4", connectionBus: "usb",
            removable: true, ejectable: true, partitions: [partition]
        )
        let endpoint = try SupervisorMountsEndpoint(
            directory: dir, driver: MockMountDriver(), discoverDisks: { [disk] }
        )

        let listWithEmptyJSON = await endpoint.response(to: request("GET", "/mounts", body: "{}"))
        XCTAssertEqual(listWithEmptyJSON.status, 200)

        let create = await endpoint.response(
            to: request(
                "POST", "/mounts",
                body: #"{"name":"DRIVE","type":"disk","usage":"media","device":"/dev/disk4s1"}"#
            ))
        XCTAssertEqual(create.status, 200)

        let reloadWithEmptyJSON = await endpoint.response(to: request("POST", "/mounts/DRIVE/reload", body: "{}"))
        XCTAssertEqual(reloadWithEmptyJSON.status, 200)

        let deleteWithEmptyJSON = await endpoint.response(to: request("DELETE", "/mounts/DRIVE", body: "{}"))
        XCTAssertEqual(deleteWithEmptyJSON.status, 200)

        let listWithNonEmptyJSON = await endpoint.response(to: request("GET", "/mounts", body: #"{"foo":"bar"}"#))
        XCTAssertEqual(listWithNonEmptyJSON.status, 400)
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
        try FileManager.default.createDirectory(
            at: logsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: jobsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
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
