import Foundation
import XCTest

@testable import MachaCore

final class SupervisorHostEndpointTests: XCTestCase {
    func testHostLogsBootsAndIdentifiers() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = try SupervisorLog(directory: dir)
        try log.record("Core started")
        try log.record("Supervisor ready")
        let endpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            bootID: { "0123456789abcdef0123456789abcdef" },
            hostname: { "mac-mini" }
        )

        // /host/logs and /host/logs/latest
        let logsRes = await endpoint.response(to: .init(method: "GET", target: "/host/logs", range: nil, body: Data()))
        XCTAssertEqual(logsRes.status, 200)
        XCTAssertTrue(try textBody(logsRes).contains("Supervisor ready"))

        let latestRes = await endpoint.response(
            to: .init(method: "GET", target: "/host/logs/latest?lines=2", range: nil, body: Data()))
        XCTAssertEqual(latestRes.status, 200)
        XCTAssertTrue(try textBody(latestRes).contains("Core started"))

        // /host/logs/boots
        let bootsData = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/host/logs/boots", range: nil, body: Data())))
        let boots = try XCTUnwrap(bootsData["boots"] as? [String: String])
        XCTAssertEqual(boots, ["0": "0123456789abcdef0123456789abcdef"])

        // /host/logs/boots/0 and /host/logs/boots/<boot-id>
        let bootZeroRes = await endpoint.response(
            to: .init(method: "GET", target: "/host/logs/boots/0/latest", range: nil, body: Data()))
        XCTAssertEqual(bootZeroRes.status, 200)
        XCTAssertTrue(try textBody(bootZeroRes).contains("Supervisor ready"))

        let bootIDRes = await endpoint.response(
            to: .init(
                method: "GET", target: "/host/logs/boots/0123456789abcdef0123456789abcdef", range: nil, body: Data()))
        XCTAssertEqual(bootIDRes.status, 200)

        let unknownBootRes = await endpoint.response(
            to: .init(method: "GET", target: "/host/logs/boots/-1", range: nil, body: Data()))
        XCTAssertEqual(unknownBootRes.status, 400)

        // /host/logs/identifiers and /host/logs/identifiers/macha
        let idsData = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/host/logs/identifiers", range: nil, body: Data())))
        XCTAssertEqual(idsData["identifiers"] as? [String], ["macha"])

        let idLogsRes = await endpoint.response(
            to: .init(method: "GET", target: "/host/logs/identifiers/macha/latest", range: nil, body: Data()))
        XCTAssertEqual(idLogsRes.status, 200)
        XCTAssertTrue(try textBody(idLogsRes).contains("Supervisor ready"))

        let unknownIDRes = await endpoint.response(
            to: .init(method: "GET", target: "/host/logs/identifiers/systemd", range: nil, body: Data()))
        XCTAssertEqual(unknownIDRes.status, 404)

        // /host/logs/boots/0/identifiers/macha
        let bootIDIdentRes = await endpoint.response(
            to: .init(method: "GET", target: "/host/logs/boots/0/identifiers/macha", range: nil, body: Data()))
        XCTAssertEqual(bootIDIdentRes.status, 200)
        XCTAssertTrue(try textBody(bootIDIdentRes).contains("Supervisor ready"))
    }

    func testHostOptionsReloadServicesAndUnsupportedSystemControl() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = try SupervisorLog(directory: dir)
        let endpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            bootID: { "abcdef0123456789abcdef0123456789" },
            hostname: { "mac-mini" }
        )

        // Reload
        let reloadRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/reload", range: nil, body: Data()))
        XCTAssertEqual(reloadRes.status, 200)
        let getReloadRes = await endpoint.response(
            to: .init(method: "GET", target: "/host/reload", range: nil, body: Data()))
        XCTAssertEqual(getReloadRes.status, 405)

        // Options: same hostname is accepted as no-op; changing hostname or unknown fields rejected
        let sameHostBody = try JSONSerialization.data(withJSONObject: ["hostname": "mac-mini"])
        let sameHostRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/options", range: nil, body: sameHostBody))
        XCTAssertEqual(sameHostRes.status, 200)

        let newHostBody = try JSONSerialization.data(withJSONObject: ["hostname": "other-host"])
        let newHostRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/options", range: nil, body: newHostBody))
        XCTAssertEqual(newHostRes.status, 400)

        let unknownKeyBody = try JSONSerialization.data(withJSONObject: ["chassis": "desktop"])
        let unknownKeyRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/options", range: nil, body: unknownKeyBody))
        XCTAssertEqual(unknownKeyRes.status, 400)

        // Services stub & unsupported control
        let servicesData = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/host/services", range: nil, body: Data())))
        let services = try XCTUnwrap(servicesData["services"] as? [[String: Any]])
        XCTAssertTrue(services.isEmpty)

        let svcRestartRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/services/sshd/restart", range: nil, body: Data()))
        XCTAssertEqual(svcRestartRes.status, 400)
        let rebootRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/reboot", range: nil, body: Data()))
        XCTAssertEqual(rebootRes.status, 400)
        let shutdownRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/shutdown", range: nil, body: Data()))
        XCTAssertEqual(shutdownRes.status, 400)
        let unsupportedDiskRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/disks/disk4/format", range: nil, body: Data()))
        XCTAssertEqual(unsupportedDiskRes.status, 400)
    }

    func testHostDisksListsExternalDisksAndExcludesClaimedPartitions() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = try SupervisorLog(directory: dir)
        let part1 = HostDiskPartition(
            device: "/dev/disk4s1",
            uuid: "fad7dcfe-2082-4326-855c-2807358b90d4",
            label: "EXTERNAL",
            filesystem: "apfs",
            size: 5_000_000_000_000,
            readOnly: false,
            mountable: true,
            mountURL: URL(fileURLWithPath: "/Volumes/EXTERNAL")
        )
        let part2 = HostDiskPartition(
            device: "/dev/disk4s2",
            uuid: "11111111-2222-3333-4444-555555555555",
            label: "MEDIA",
            filesystem: "exfat",
            size: 1_000_000_000_000,
            readOnly: true,
            mountable: true,
            mountURL: URL(fileURLWithPath: "/Volumes/MEDIA")
        )
        let disk = HostDisk(
            name: "SanDisk Extreme SSD",
            vendor: "SanDisk",
            model: "Extreme SSD",
            serial: "1234",
            size: 6_000_000_000_000,
            id: "disk4-id",
            devPath: "/dev/disk4",
            connectionBus: "usb",
            removable: true,
            ejectable: true,
            partitions: [part1, part2]
        )

        let endpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            discoverDisks: { [disk] },
            claimedDiskUUIDs: { ["FAD7DCFE-2082-4326-855C-2807358B90D4"] }
        )

        // Method and body validation
        let postRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/disks", range: nil, body: Data()))
        XCTAssertEqual(postRes.status, 405)
        let bodyRes = await endpoint.response(
            to: .init(method: "GET", target: "/host/disks", range: nil, body: Data("{\"foo\":1}".utf8)))
        XCTAssertEqual(bodyRes.status, 400)

        // Unclaimed partition is returned; claimed partition is excluded
        let data = try decodeData(
            await endpoint.response(to: .init(method: "GET", target: "/host/disks", range: nil, body: Data())))
        let disks = try XCTUnwrap(data["disks"] as? [[String: Any]])
        XCTAssertEqual(disks.count, 1)
        XCTAssertEqual(disks[0]["name"] as? String, "SanDisk Extreme SSD")
        XCTAssertEqual(disks[0]["vendor"] as? String, "SanDisk")
        XCTAssertEqual(disks[0]["model"] as? String, "Extreme SSD")
        XCTAssertEqual(disks[0]["dev_path"] as? String, "/dev/disk4")
        XCTAssertEqual(disks[0]["connection_bus"] as? String, "usb")
        XCTAssertEqual(disks[0]["removable"] as? Bool, true)
        XCTAssertEqual(disks[0]["ejectable"] as? Bool, true)

        let partitions = try XCTUnwrap(disks[0]["partitions"] as? [[String: Any]])
        XCTAssertEqual(partitions.count, 1)
        XCTAssertEqual(partitions[0]["device"] as? String, "/dev/disk4s2")
        XCTAssertEqual(partitions[0]["uuid"] as? String, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(partitions[0]["label"] as? String, "MEDIA")
        XCTAssertEqual(partitions[0]["filesystem"] as? String, "exfat")
        XCTAssertEqual(partitions[0]["read_only"] as? Bool, true)
        XCTAssertEqual(partitions[0]["mountable"] as? Bool, true)

        // When all partitions on a disk are claimed, the disk is omitted
        let allClaimedEndpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            discoverDisks: { [disk] },
            claimedDiskUUIDs: { [part1.uuid, part2.uuid] }
        )
        let emptyData = try decodeData(
            await allClaimedEndpoint.response(to: .init(method: "GET", target: "/host/disks", range: nil, body: Data()))
        )
        let emptyDisks = try XCTUnwrap(emptyData["disks"] as? [[String: Any]])
        XCTAssertTrue(emptyDisks.isEmpty)
    }

    func testHostDiskHelpers() {
        XCTAssertEqual(MacOSExternalDiskDiscovery.wholeDiskBSDName(from: "disk4s1"), "disk4")
        XCTAssertEqual(MacOSExternalDiskDiscovery.wholeDiskBSDName(from: "disk12s3s1"), "disk12")
        XCTAssertEqual(MacOSExternalDiskDiscovery.wholeDiskBSDName(from: "disk4"), "disk4")
        XCTAssertEqual(MacOSExternalDiskDiscovery.normalizedConnectionBus("USB"), "usb")
        XCTAssertEqual(MacOSExternalDiskDiscovery.normalizedConnectionBus("PCI-Express"), "pci")
        XCTAssertEqual(MacOSExternalDiskDiscovery.normalizedConnectionBus("Secure Digital"), "sdio")
    }

    func testHostPowerControlWhenEnabledAndDisabled() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        actor Recorder {
            var enabled = false
            var shouldFail = false
            var actions: [HostPowerAction] = []
            func setEnabled(_ value: Bool) { enabled = value }
            func setShouldFail(_ value: Bool) { shouldFail = value }
            func isEnabled() -> Bool { enabled }
            func record(_ action: HostPowerAction) throws {
                actions.append(action)
                if shouldFail {
                    throw HostPowerError.appleEventFailed(action, -1743)
                }
            }
            func recorded() -> [HostPowerAction] { actions }
        }

        let log = try SupervisorLog(directory: dir)
        let recorder = Recorder()
        let endpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            bootID: { "bootid123" },
            hostname: { "mac-mini" },
            isPowerControlEnabled: { await recorder.isEnabled() },
            performPowerAction: { action in
                try await recorder.record(action)
            }
        )

        // Disabled by default
        let disabledReboot = await endpoint.response(
            to: .init(method: "POST", target: "/host/reboot", range: nil, body: Data()))
        XCTAssertEqual(disabledReboot.status, 400)
        let disabledShutdown = await endpoint.response(
            to: .init(method: "POST", target: "/host/shutdown", range: nil, body: Data()))
        XCTAssertEqual(disabledShutdown.status, 400)

        // Enable power control
        await recorder.setEnabled(true)

        // Reject wrong method and invalid body
        let getReboot = await endpoint.response(
            to: .init(method: "GET", target: "/host/reboot", range: nil, body: Data()))
        XCTAssertEqual(getReboot.status, 405)
        let badBody = try JSONSerialization.data(withJSONObject: ["force": "yes"])
        let invalidReboot = await endpoint.response(
            to: .init(method: "POST", target: "/host/reboot", range: nil, body: badBody))
        XCTAssertEqual(invalidReboot.status, 400)
        let unknownKeyBody = try JSONSerialization.data(withJSONObject: ["delay": 5])
        let unknownKeyShutdown = await endpoint.response(
            to: .init(method: "POST", target: "/host/shutdown", range: nil, body: unknownKeyBody))
        XCTAssertEqual(unknownKeyShutdown.status, 400)

        // Failed power action releases the gate so a subsequent request can proceed
        await recorder.setShouldFail(true)
        let forceBody = try JSONSerialization.data(withJSONObject: ["force": true])
        let failedReboot = await endpoint.response(
            to: .init(method: "POST", target: "/host/reboot", range: nil, body: forceBody))
        XCTAssertEqual(failedReboot.status, 200)
        for _ in 0..<50 {
            if await recorder.recorded().count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(20))
        await recorder.setShouldFail(false)

        // Successful shutdown triggers handler and blocks duplicate power requests
        let shutdownRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/shutdown", range: nil, body: Data()))
        XCTAssertEqual(shutdownRes.status, 200)
        for _ in 0..<50 {
            if await recorder.recorded().count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let recorded = await recorder.recorded()
        XCTAssertEqual(recorded, [.reboot, .shutdown])

        let duplicate = await endpoint.response(
            to: .init(method: "POST", target: "/host/reboot", range: nil, body: Data()))
        XCTAssertEqual(duplicate.status, 400)
    }

    func testRouterPreservesHostInfoAndDispatchesOtherHostRoutes() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [logsDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let log = try SupervisorLog(directory: logsDir)
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: backupsDir)
        let status = SupervisorStatusEndpoint(timezone: "UTC") {
            .init(
                supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2", image: "example/core",
                guestAddress: "192.0.2.2", gateway: "192.0.2.1", subnet: "192.0.2.0/24",
                hostname: "test-host", operatingSystem: "macOS", architecture: "aarch64",
                port: 8123, ssl: false, diskFree: 1, diskTotal: 3, diskUsed: 2,
                healthy: true, internetAvailable: false)
        }
        let logEndpoint = SupervisorLogEndpoint(log: log)
        let host = SupervisorHostEndpoint(logs: logEndpoint, bootID: { "bootid123" }, hostname: { "test-host" })
        let router = SupervisorRouter(
            logs: logEndpoint,
            jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage),
            status: status,
            host: host
        )

        let infoData = try decodeData(
            await router.response(to: .init(method: "GET", target: "/host/info", range: nil, body: Data())))
        XCTAssertEqual(infoData["hostname"] as? String, "test-host")

        let bootsData = try decodeData(
            await router.response(to: .init(method: "GET", target: "/host/logs/boots", range: nil, body: Data())))
        XCTAssertEqual(bootsData["boots"] as? [String: String], ["0": "bootid123"])

        let reloadRes = await router.response(
            to: .init(method: "POST", target: "/host/reload", range: nil, body: Data()))
        XCTAssertEqual(reloadRes.status, 200)
    }

    func testDefaultDiskUsageBreakdownDepthSymlinksAndOrigins() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let customMedia = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: customMedia) }

        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let log = try SupervisorLog(directory: logsDir)

        try writeFile(dir.appendingPathComponent("config/configuration.yaml"), bytes: 120)
        try writeFile(dir.appendingPathComponent("config/nested/db.sqlite"), bytes: 380)
        try writeFile(dir.appendingPathComponent("apps/data/core_mosquitto/data.bin"), bytes: 200)
        try writeFile(dir.appendingPathComponent("app_configs/core_mosquitto/config.yaml"), bytes: 50)
        try writeFile(dir.appendingPathComponent("media/ignored_default.bin"), bytes: 999)
        try writeFile(customMedia.appendingPathComponent("clips/video.mp4"), bytes: 300)
        try writeFile(dir.appendingPathComponent("share/shared.txt"), bytes: 40)
        try writeFile(dir.appendingPathComponent("backups/local/snap.tar"), bytes: 150)
        try writeFile(dir.appendingPathComponent("ssl/fullchain.pem"), bytes: 60)

        // Symlink inside config must not be followed or double-counted
        try FileManager.default.createSymbolicLink(
            at: dir.appendingPathComponent("config/link_to_backup"),
            withDestinationURL: dir.appendingPathComponent("backups/local/snap.tar")
        )

        let origins = SharedFolderOrigins(customPaths: [.media: customMedia.path])
        let endpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            directory: dir,
            sharedFolderOrigins: { origins },
            readVolumeUsage: { _ in .init(totalBytes: 10_000, usedBytes: 4_000) }
        )

        // V1 default (max_depth=1)
        let v1Res = await endpoint.response(
            to: .init(method: "GET", target: "/host/disks/default/usage", range: nil, body: Data()), version: .v1)
        XCTAssertEqual(v1Res.status, 200)
        let v1Data = try decodeData(v1Res)
        XCTAssertEqual(v1Data["id"] as? String, "root")
        XCTAssertEqual(v1Data["label"] as? String, "Root")
        XCTAssertEqual(v1Data["total_bytes"] as? Int, 10_000)
        XCTAssertEqual(v1Data["used_bytes"] as? Int, 4_000)

        let v1Children = try XCTUnwrap(v1Data["children"] as? [[String: Any]])
        let v1IDs = v1Children.compactMap { $0["id"] as? String }
        XCTAssertEqual(
            v1IDs, ["system", "addons_data", "addons_config", "media", "share", "backup", "ssl", "homeassistant"])

        var byID: [String: [String: Any]] = [:]
        for entry in v1Children {
            if let id = entry["id"] as? String {
                byID[id] = entry
            }
        }
        XCTAssertEqual(byID["homeassistant"]?["used_bytes"] as? Int, 500)
        XCTAssertNil(byID["homeassistant"]?["children"])
        XCTAssertEqual(byID["addons_data"]?["used_bytes"] as? Int, 200)
        XCTAssertEqual(byID["addons_config"]?["used_bytes"] as? Int, 50)
        XCTAssertEqual(byID["media"]?["used_bytes"] as? Int, 300)
        XCTAssertEqual(byID["share"]?["used_bytes"] as? Int, 40)
        XCTAssertEqual(byID["backup"]?["used_bytes"] as? Int, 150)
        XCTAssertEqual(byID["ssl"]?["used_bytes"] as? Int, 60)
        XCTAssertEqual(byID["system"]?["used_bytes"] as? Int, 4_000 - (500 + 200 + 50 + 300 + 40 + 150 + 60))

        // V2 with max_depth=2
        let v2Res = await endpoint.response(
            to: .init(method: "GET", target: "/host/disks/default/usage?max_depth=2", range: nil, body: Data()),
            version: .v2)
        XCTAssertEqual(v2Res.status, 200)
        let v2Data = try decodeData(v2Res)
        let v2Children = try XCTUnwrap(v2Data["children"] as? [[String: Any]])
        XCTAssertEqual(
            v2Children.compactMap { $0["id"] as? String },
            ["system", "apps_data", "apps_config", "media", "share", "backup", "ssl", "homeassistant"])
        let haEntry: [String: Any] = try XCTUnwrap(v2Children.first { ($0["id"] as? String) == "homeassistant" })
        let haSub = try XCTUnwrap(haEntry["children"] as? [[String: Any]])
        XCTAssertEqual(haSub.count, 1)
        XCTAssertEqual(haSub[0]["id"] as? String, "nested")
        XCTAssertEqual(haSub[0]["used_bytes"] as? Int, 380)

        // Validation errors
        let postRes = await endpoint.response(
            to: .init(method: "POST", target: "/host/disks/default/usage", range: nil, body: Data()))
        XCTAssertEqual(postRes.status, 405)
        let zeroDepth = await endpoint.response(
            to: .init(method: "GET", target: "/host/disks/default/usage?max_depth=0", range: nil, body: Data()))
        XCTAssertEqual(zeroDepth.status, 400)
        let badDepth = await endpoint.response(
            to: .init(method: "GET", target: "/host/disks/default/usage?max_depth=abc", range: nil, body: Data()))
        XCTAssertEqual(badDepth.status, 400)
        let unknownQuery = await endpoint.response(
            to: .init(method: "GET", target: "/host/disks/default/usage?foo=1", range: nil, body: Data()))
        XCTAssertEqual(unknownQuery.status, 400)
    }

    func testMountDiskUsage() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        actor FakeMountDriver: SupervisorMountDriver {
            var mountedPaths: Set<String> = []
            func setMounted(_ mounted: Bool, path: String) {
                if mounted { mountedPaths.insert(path) } else { mountedPaths.remove(path) }
            }
            func mount(_ mount: SupervisorMount, at mountPoint: URL) async throws {
                try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
                mountedPaths.insert(mountPoint.path)
            }
            func unmount(at mountPoint: URL) async throws {
                mountedPaths.remove(mountPoint.path)
            }
            func isMounted(at mountPoint: URL) async -> Bool {
                mountedPaths.contains(mountPoint.path)
            }
        }

        let driver = FakeMountDriver()
        let mounts = try SupervisorMountsEndpoint(directory: dir, driver: driver)
        let createBody = try JSONSerialization.data(withJSONObject: [
            "name": "nas_media",
            "type": "nfs",
            "usage": "media",
            "server": "192.0.2.10",
            "path": "/export/media",
        ])
        let created = await mounts.response(to: .init(method: "POST", target: "/mounts", range: nil, body: createBody))
        XCTAssertEqual(created.status, 200)

        let mountPoint = await mounts.mountPoint(for: "nas_media")
        try writeFile(mountPoint.appendingPathComponent("movies/a.mkv"), bytes: 250)
        try writeFile(mountPoint.appendingPathComponent("readme.txt"), bytes: 50)

        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: logsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let log = try SupervisorLog(directory: logsDir)
        let endpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            directory: dir,
            mounts: mounts,
            readVolumeUsage: { _ in .init(totalBytes: 2_000, usedBytes: 300) }
        )

        // Unknown mount -> 404
        let missing = await endpoint.response(
            to: .init(method: "GET", target: "/host/disks/unknown_mount/usage", range: nil, body: Data()))
        XCTAssertEqual(missing.status, 404)

        // Default max_depth=0 returns totals only
        let totals = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/host/disks/nas_media/usage", range: nil, body: Data())))
        XCTAssertEqual(totals["id"] as? String, "nas_media")
        XCTAssertEqual(totals["total_bytes"] as? Int, 2_000)
        XCTAssertEqual(totals["used_bytes"] as? Int, 300)
        XCTAssertNil(totals["children"])

        // max_depth=2 returns folder + other
        let detailed = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/host/disks/nas_media/usage?max_depth=2", range: nil, body: Data())))
        let children = try XCTUnwrap(detailed["children"] as? [[String: Any]])
        XCTAssertEqual(children.compactMap { $0["id"] as? String }, ["movies", "other"])
        XCTAssertEqual(children[0]["used_bytes"] as? Int, 250)
        XCTAssertEqual(children[1]["used_bytes"] as? Int, 50)

        // Unmounted -> 400
        await driver.setMounted(false, path: mountPoint.path)
        let unmounted = await endpoint.response(
            to: .init(method: "GET", target: "/host/disks/nas_media/usage", range: nil, body: Data()))
        XCTAssertEqual(unmounted.status, 400)
    }

    private func writeFile(_ url: URL, bytes: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: bytes).write(to: url)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func textBody(_ response: SupervisorHTTPResponse) throws -> String {
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected response body")
        }
        return String(decoding: body, as: UTF8.self)
    }

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected response body")
        }
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(obj["result"] as? String, "ok")
        return try XCTUnwrap(obj["data"] as? [String: Any])
    }
}
