import Foundation
import XCTest

@testable import MachaCore

@MainActor
final class SupervisorStatusEndpointTests: XCTestCase {
    func testStatusUsesRuntimeFactsAndReportsSupportedOS() async throws {
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let root = try await data(endpoint, "/info")
        XCTAssertEqual(root["hassos"] as? String, "macOS 26.2")
        XCTAssertEqual(root["docker"] as? String, "not installed")
        XCTAssertEqual(root["supported"] as? Bool, true)
        XCTAssertEqual(root["hostname"] as? String, "test-host")
        XCTAssertEqual(root["features"] as? [String], [])
        let supervisor = try await data(endpoint, "/supervisor/info")
        XCTAssertEqual(supervisor["supported"] as? Bool, true)
        let host = try await data(endpoint, "/host/info")
        XCTAssertEqual(host["features"] as? [String], [])
        let core = try await data(endpoint, "/core/info")
        XCTAssertEqual(core["ip_address"] as? String, "192.0.2.2")
        XCTAssertEqual(core["port"] as? Int, 9999)
        let network = try await data(endpoint, "/network/info")
        let compatibilityNetwork = try XCTUnwrap(network["docker"] as? [String: String])
        XCTAssertEqual(compatibilityNetwork["address"], "192.0.2.0/24")
        let os = try await data(endpoint, "/os/info")
        XCTAssertEqual(os["version"] as? String, "macOS 26.2")
        XCTAssertEqual(os["update_available"] as? Bool, false)
        XCTAssertTrue(os["board"] is NSNull)
        XCTAssertEqual(
            SupervisorStatusEndpoint.hostOperatingSystemString(
                .init(majorVersion: 26, minorVersion: 2, patchVersion: 0)),
            "macOS 26.2"
        )
        XCTAssertEqual(
            SupervisorStatusEndpoint.hostOperatingSystemString(
                .init(majorVersion: 15, minorVersion: 3, patchVersion: 1)),
            "macOS 15.3.1"
        )
        XCTAssertEqual(
            SupervisorStatusEndpoint.decodeIORegistryString(Data("Mac mini (2024)\0".utf8)),
            "Mac mini (2024)"
        )
        XCTAssertEqual(
            SupervisorStatusEndpoint.decodeIORegistryString("MacBook Pro"),
            "MacBook Pro"
        )
        XCTAssertNil(SupervisorStatusEndpoint.decodeIORegistryString(Data("\0".utf8)))
        XCTAssertNil(SupervisorStatusEndpoint.decodeIORegistryString(nil))
        XCTAssertFalse((SupervisorStatusEndpoint.hostBoardString() ?? "").isEmpty)
    }

    func testStatusReportsBoardInOSInfo() async throws {
        let factsWithBoard = SupervisorStatusEndpoint.Facts(
            supervisorVersion: "0.1.0", coreVersion: "2026.12.2", image: "example/core",
            guestAddress: "192.0.2.2", gateway: "192.0.2.1", subnet: "192.0.2.0/24",
            hostname: "test-host", operatingSystem: "macOS 26.2",
            board: "Mac mini (2024)", architecture: "aarch64",
            port: 9999, ssl: false, diskFree: 10, diskTotal: 100, diskUsed: 90,
            healthy: true, internetAvailable: true
        )
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { factsWithBoard }
        let os = try await data(endpoint, "/os/info")
        XCTAssertEqual(os["board"] as? String, "Mac mini (2024)")
    }

    func testStatusReportsHostPowerFeaturesWhenEnabled() async throws {
        let factsWithPower = SupervisorStatusEndpoint.Facts(
            supervisorVersion: "0.1.0", coreVersion: "2026.12.2", image: "example/core",
            guestAddress: "192.0.2.2", gateway: "192.0.2.1", subnet: "192.0.2.0/24",
            hostname: "test-host", operatingSystem: "macOS 26.2", architecture: "aarch64",
            port: 9999, ssl: false, diskFree: 10, diskTotal: 100, diskUsed: 90,
            healthy: true, internetAvailable: true,
            features: ["reboot", "shutdown"]
        )
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { factsWithPower }
        let root = try await data(endpoint, "/info")
        XCTAssertEqual(root["features"] as? [String], ["reboot", "shutdown"])
        let host = try await data(endpoint, "/host/info")
        XCTAssertEqual(host["features"] as? [String], ["reboot", "shutdown"])
    }

    func testStatusReportsAvailableOSUpdateInOSInfoAndAvailableUpdates() async throws {
        let factsWithOSUpdate = SupervisorStatusEndpoint.Facts(
            supervisorVersion: "0.1.0", coreVersion: "2026.12.2", image: "example/core",
            guestAddress: "192.0.2.2", gateway: "192.0.2.1", subnet: "192.0.2.0/24",
            hostname: "test-host", operatingSystem: "macOS 26.2", osVersionLatest: "macOS 26.3",
            architecture: "aarch64",
            port: 9999, ssl: false, diskFree: 10, diskTotal: 100, diskUsed: 90,
            healthy: true, internetAvailable: true
        )
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { factsWithOSUpdate }
        let os = try await data(endpoint, "/os/info")
        XCTAssertEqual(os["version"] as? String, "macOS 26.2")
        XCTAssertEqual(os["version_latest"] as? String, "macOS 26.3")
        XCTAssertEqual(os["update_available"] as? Bool, true)

        let available = try await data(endpoint, "/available_updates")
        let updates = try XCTUnwrap(available["available_updates"] as? [[String: Any]])
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates[0]["update_type"] as? String, "os")
        XCTAssertEqual(updates[0]["name"] as? String, "macOS")
        XCTAssertEqual(updates[0]["panel_path"] as? String, "/update-available/os")
        XCTAssertEqual(updates[0]["version_latest"] as? String, "macOS 26.3")
    }

    func testOptionsAreValidatedBeforeUpdatingStatus() async throws {
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let invalid = await endpoint.response(
            to: request(
                "/supervisor/options", method: "POST",
                body: #"{"timezone":"Australia/Sydney","diagnostics":true}"#
            ))
        XCTAssertEqual(invalid.status, 400)
        var info = try await data(endpoint, "/supervisor/info")
        XCTAssertEqual(info["timezone"] as? String, "UTC")
        let updated = await endpoint.response(
            to: request(
                "/supervisor/options", method: "POST",
                body: #"{"timezone":"Australia/Sydney","country":"AU","diagnostics":false}"#
            ))
        XCTAssertEqual(updated.status, 200)
        info = try await data(endpoint, "/supervisor/info")
        XCTAssertEqual(info["timezone"] as? String, "Australia/Sydney")
        XCTAssertEqual(info["country"] as? String, "AU")
        let update = await endpoint.response(to: request("/supervisor/update", method: "POST"))
        XCTAssertEqual(update.status, 400)
    }

    func testCoreUpdatesAllOptionsAndPersistsAcrossReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macha-core-opts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let endpoint = try SupervisorStatusEndpoint(timezone: "UTC", directory: root) { Self.facts }
        let update = await endpoint.response(
            to: request(
                "/core/options", method: "POST",
                body:
                    #"{"boot":false,"image":"ghcr.io/custom/core","port":8443,"ssl":true,"watchdog":true,"audio_input":"mic0","audio_output":"spk0","backups_exclude_database":true,"duplicate_log_file":true,"refresh_token":"secret-token"}"#
            ))
        XCTAssertEqual(update.status, 200)

        let invalidTokenType = await endpoint.response(
            to: request(
                "/core/options", method: "POST", body: #"{"refresh_token":123}"#
            ))
        XCTAssertEqual(invalidTokenType.status, 400)
        let booleanPort = await endpoint.response(
            to: request(
                "/core/options", method: "POST", body: #"{"port":true}"#
            ))
        XCTAssertEqual(booleanPort.status, 400)
        let emptyImage = await endpoint.response(
            to: request(
                "/core/options", method: "POST", body: #"{"image":"   "}"#
            ))
        XCTAssertEqual(emptyImage.status, 400)
        let unknownKey = await endpoint.response(
            to: request(
                "/core/options", method: "POST", body: #"{"unknown":true}"#
            ))
        XCTAssertEqual(unknownKey.status, 400)

        let reloaded = try SupervisorStatusEndpoint(timezone: "UTC", directory: root) { Self.facts }
        let info = try await data(reloaded, "/core/info")
        XCTAssertEqual(info["boot"] as? Bool, false)
        XCTAssertEqual(info["image"] as? String, "ghcr.io/custom/core")
        XCTAssertEqual(info["port"] as? Int, 8443)
        XCTAssertEqual(info["ssl"] as? Bool, true)
        XCTAssertEqual(info["watchdog"] as? Bool, true)
        XCTAssertEqual(info["audio_input"] as? String, "mic0")
        XCTAssertEqual(info["audio_output"] as? String, "spk0")
        XCTAssertEqual(info["backups_exclude_database"] as? Bool, true)
        XCTAssertEqual(info["duplicate_log_file"] as? Bool, true)
        XCTAssertNil(info["refresh_token"])

        let saved = try SupervisorSetup.readOptions(directory: root)
        XCTAssertEqual(saved.coreRefreshToken, "secret-token")

        let resetNulls = await reloaded.response(
            to: request(
                "/core/options", method: "POST",
                body: #"{"image":null,"audio_input":null,"audio_output":null,"refresh_token":null}"#
            ))
        XCTAssertEqual(resetNulls.status, 200)
        let resetInfo = try await data(reloaded, "/core/info")
        XCTAssertEqual(resetInfo["image"] as? String, Self.facts.image)
        XCTAssertTrue(resetInfo["audio_input"] is NSNull)
        XCTAssertTrue(resetInfo["audio_output"] is NSNull)
        XCTAssertNil(try SupervisorSetup.readOptions(directory: root).coreRefreshToken)
    }

    func testAppRoutesAreNotHandledAsStatusRequests() async {
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let apps = await endpoint.response(to: request("/addons"))
        XCTAssertEqual(apps.status, 404)
        let store = await endpoint.response(to: request("/store"))
        XCTAssertEqual(store.status, 404)
    }

    func testSupervisorInfoIncludesV1Fields() async throws {
        let facts = SupervisorStatusEndpoint.Facts(
            supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2",
            image: "example/core", guestAddress: "192.0.2.2", gateway: "192.0.2.1",
            subnet: "192.0.2.0/24", hostname: "test-host", operatingSystem: "macOS",
            architecture: "aarch64", port: 8123, ssl: false, diskFree: 1, diskTotal: 3,
            diskUsed: 2, healthy: true, internetAvailable: false,
            addons: [
                .init(
                    name: "File Editor", slug: "core_configurator", version: "5.8.0",
                    versionLatest: "5.8.0", updateAvailable: false, state: "started",
                    repository: "core", icon: true)
            ],
            addonsRepositories: [
                .init(name: "Home Assistant Apps", slug: "core")
            ]
        )
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { facts }
        let info = try await data(endpoint, "/supervisor/info")
        XCTAssertEqual(info["wait_boot"] as? Int, 5)
        XCTAssertTrue(info["version_url"] is NSNull)
        XCTAssertTrue(info["os_update_repo"] is NSNull)
        let addons = try XCTUnwrap(info["addons"] as? [[String: Any]])
        XCTAssertEqual(addons.count, 1)
        XCTAssertEqual(addons[0]["slug"] as? String, "core_configurator")
        XCTAssertEqual(addons[0]["name"] as? String, "File Editor")
        XCTAssertEqual(addons[0]["state"] as? String, "started")
        XCTAssertEqual(addons[0]["icon"] as? Bool, true)
        let repos = try XCTUnwrap(info["addons_repositories"] as? [[String: Any]])
        XCTAssertEqual(repos.count, 1)
        XCTAssertEqual(repos[0]["slug"] as? String, "core")
        XCTAssertEqual(repos[0]["name"] as? String, "Home Assistant Apps")
    }

    func testSupervisorAndCoreOptionsPersistAcrossRestarts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)

        let first = try SupervisorStatusEndpoint(timezone: "UTC", directory: directory) { Self.facts }
        let svUpdate = await first.response(
            to: request(
                "/supervisor/options", method: "POST",
                body: #"{"timezone":"Australia/Sydney","country":"AU"}"#
            ))
        XCTAssertEqual(svUpdate.status, 200)
        let coreUpdate = await first.response(
            to: request(
                "/core/options", method: "POST",
                body: #"{"port":8443,"ssl":true}"#
            ))
        XCTAssertEqual(coreUpdate.status, 200)

        let reloaded = try SupervisorStatusEndpoint(timezone: "UTC", directory: directory) { Self.facts }
        let svInfo = try await data(reloaded, "/supervisor/info")
        XCTAssertEqual(svInfo["timezone"] as? String, "Australia/Sydney")
        XCTAssertEqual(svInfo["country"] as? String, "AU")
        let coreInfo = try await data(reloaded, "/core/info")
        XCTAssertEqual(coreInfo["port"] as? Int, 8443)
        XCTAssertEqual(coreInfo["ssl"] as? Bool, true)
        let tz = await reloaded.currentTimezone
        let port = await reloaded.currentCorePort
        let ssl = await reloaded.currentCoreSSL
        XCTAssertEqual(tz, "Australia/Sydney")
        XCTAssertEqual(port, 8443)
        XCTAssertEqual(ssl, true)
    }

    func testHostInfoPopulatesTimeFields() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1_766_127_892.5)
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC", now: { fixedDate }, readFacts: { Self.facts })
        let host = try await data(endpoint, "/host/info")
        XCTAssertEqual(host["timezone"] as? String, "UTC")
        XCTAssertEqual(host["dt_utc"] as? String, "2025-12-19T07:04:52.500Z")
        XCTAssertEqual(host["dt_synchronized"] as? Bool, true)
        XCTAssertEqual(host["use_ntp"] as? Bool, true)
    }

    func testFullSupervisorOptionsValidationAndPersistence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .initialize)

        actor Recorder {
            var repos: [[String]] = []
            func record(_ value: [String]) { repos.append(value) }
        }
        let recorder = Recorder()

        let endpoint = try SupervisorStatusEndpoint(
            timezone: "UTC",
            directory: directory,
            reconcileRepositories: { sources in await recorder.record(sources) },
            readFacts: { Self.facts }
        )

        // Reject invalid channel, logging, wait_boot, and non-bool feature flag
        let invalidChannel = await endpoint.response(
            to: request(
                "/supervisor/options", method: "POST",
                body: #"{"channel":"nightly"}"#))
        XCTAssertEqual(invalidChannel.status, 400)
        let invalidLogging = await endpoint.response(
            to: request(
                "/supervisor/options", method: "POST",
                body: #"{"logging":"trace"}"#))
        XCTAssertEqual(invalidLogging.status, 400)
        let invalidWaitBoot = await endpoint.response(
            to: request(
                "/supervisor/options", method: "POST",
                body: #"{"wait_boot":0}"#))
        XCTAssertEqual(invalidWaitBoot.status, 400)
        let invalidFeatureFlag = await endpoint.response(
            to: request(
                "/supervisor/options", method: "POST",
                body: #"{"feature_flags":{"x":"yes"}}"#))
        XCTAssertEqual(invalidFeatureFlag.status, 400)

        // Update all supported Supervisor options
        let payload = """
            {
                "channel": "beta",
                "logging": "debug",
                "debug": true,
                "debug_block": true,
                "auto_update": true,
                "detect_blocking_io": true,
                "feature_flags": {"experimental": true},
                "wait_boot": 12,
                "addons_repositories": ["https://github.com/example/repo"]
            }
            """
        let updateRes = await endpoint.response(to: request("/supervisor/options", method: "POST", body: payload))
        XCTAssertEqual(updateRes.status, 200)
        let recordedRepos = await recorder.repos
        XCTAssertEqual(recordedRepos, [["https://github.com/example/repo"]])

        // Reopen and verify persistence in /supervisor/info and /info
        let reloaded = try SupervisorStatusEndpoint(timezone: "UTC", directory: directory) { Self.facts }
        let svInfo = try await data(reloaded, "/supervisor/info")
        XCTAssertEqual(svInfo["channel"] as? String, "beta")
        XCTAssertEqual(svInfo["logging"] as? String, "debug")
        XCTAssertEqual(svInfo["debug"] as? Bool, true)
        XCTAssertEqual(svInfo["debug_block"] as? Bool, true)
        XCTAssertEqual(svInfo["auto_update"] as? Bool, true)
        XCTAssertEqual(svInfo["detect_blocking_io"] as? Bool, true)
        XCTAssertEqual(svInfo["wait_boot"] as? Int, 12)
        let flags = try XCTUnwrap(svInfo["feature_flags"] as? [String: Bool])
        XCTAssertEqual(flags["supervisor_v2_api"], true)
        XCTAssertEqual(flags["experimental"], true)

        let rootInfo = try await data(reloaded, "/info")
        XCTAssertEqual(rootInfo["channel"] as? String, "beta")
        XCTAssertEqual(rootInfo["logging"] as? String, "debug")
    }

    func testSupervisorStatsLifecycleAndUpdateEndpoints() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [logsDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: dir) }

        actor Counters {
            var refreshes = 0
            var repairs = 0
            func incRefresh() { refreshes += 1 }
            func incRepair() { repairs += 1 }
        }
        let counters = Counters()

        let factsWithUpdates = SupervisorStatusEndpoint.Facts(
            supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2",
            image: "example/core", guestAddress: "192.0.2.2", gateway: "192.0.2.1",
            subnet: "192.0.2.0/24", hostname: "test-host", operatingSystem: "macOS 26.2",
            architecture: "aarch64", port: 9999, ssl: false, diskFree: 1, diskTotal: 3,
            diskUsed: 2, healthy: true, internetAvailable: true,
            addons: [
                .init(
                    name: "File Editor", slug: "core_configurator", version: "5.8.0",
                    versionLatest: "5.9.0", updateAvailable: true, state: "started",
                    repository: "core", icon: true),
                .init(
                    name: "SSH", slug: "core_ssh", version: "9.0.0",
                    versionLatest: "9.0.0", updateAvailable: false, state: "started",
                    repository: "core", icon: false),
            ]
        )

        let fixedStats = SupervisorAppStats(
            cpuPercent: 1.5, cpuUsage: 123_456, cpuSystemUsage: 0, onlineCPUs: 8,
            memoryUsage: 1024, memoryLimit: 4096, memoryPercent: 25.0,
            networkRx: 10, networkTx: 20, blkRead: 30, blkWrite: 40
        )

        let status = SupervisorStatusEndpoint(
            timezone: "UTC",
            readSupervisorStats: { fixedStats },
            refreshUpdates: { await counters.incRefresh() },
            repairSupervisor: { await counters.incRepair() },
            readFacts: { factsWithUpdates }
        )

        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: try SupervisorLog(directory: logsDir)),
            jobs: SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: jobsDir)),
            downloads: SupervisorBackupDownloadEndpoint(storage: try SupervisorBackupStorage(directory: backupsDir)),
            status: status
        )

        // GET /supervisor/stats (V1 & V2)
        let v1StatsRes = await router.response(to: request("/supervisor/stats"))
        XCTAssertEqual(v1StatsRes.status, 200)
        let v1Stats = try decodeData(v1StatsRes)
        XCTAssertEqual(v1Stats["cpu_percent"] as? Double, 1.5)
        XCTAssertEqual(v1Stats["memory_usage"] as? Int, 1024)
        XCTAssertNil(v1Stats["cpu_usage"])

        let v2StatsRes = await router.response(to: request("/v2/supervisor/stats"))
        XCTAssertEqual(v2StatsRes.status, 200)
        let v2Stats = try decodeData(v2StatsRes)
        XCTAssertEqual(v2Stats["cpu_usage"] as? Int, 123_456)
        XCTAssertEqual(v2Stats["online_cpus"] as? Int, 8)
        XCTAssertNil(v2Stats["cpu_percent"])

        // Live process stats helper returns real host limits
        let liveStats = SupervisorStatusEndpoint.currentProcessStats()
        XCTAssertGreaterThan(liveStats.memoryLimit, 0)
        XCTAssertGreaterThan(liveStats.onlineCPUs, 0)

        // POST /supervisor/reload, /supervisor/repair, /supervisor/restart
        let reloadRes = await router.response(to: request("/supervisor/reload", method: "POST"))
        XCTAssertEqual(reloadRes.status, 200)
        let repairRes = await router.response(to: request("/supervisor/repair", method: "POST"))
        XCTAssertEqual(repairRes.status, 200)
        let restartRes = await router.response(to: request("/supervisor/restart", method: "POST"))
        XCTAssertEqual(restartRes.status, 400)
        let restartGetRes = await router.response(to: request("/supervisor/restart", method: "GET"))
        XCTAssertEqual(restartGetRes.status, 405)

        // POST /refresh_updates, /reload_updates (V1 only)
        let refreshRes = await router.response(to: request("/refresh_updates", method: "POST"))
        XCTAssertEqual(refreshRes.status, 200)
        let reloadUpdatesRes = await router.response(to: request("/reload_updates", method: "POST"))
        XCTAssertEqual(reloadUpdatesRes.status, 200)
        let refreshCount = await counters.refreshes
        let repairCount = await counters.repairs
        XCTAssertEqual(refreshCount, 3)
        XCTAssertEqual(repairCount, 1)

        // GET /available_updates (V1 only)
        let v1Updates = try decodeData(await router.response(to: request("/available_updates")))
        let v1List = try XCTUnwrap(v1Updates["available_updates"] as? [[String: Any]])
        XCTAssertEqual(v1List.count, 1)
        XCTAssertEqual(v1List[0]["update_type"] as? String, "addon")
        XCTAssertEqual(v1List[0]["name"] as? String, "File Editor")
        XCTAssertEqual(v1List[0]["version_latest"] as? String, "5.9.0")
        XCTAssertEqual(v1List[0]["icon"] as? String, "/addons/core_configurator/icon")

        let v2Updates = await router.response(to: request("/v2/available_updates"))
        XCTAssertEqual(v2Updates.status, 404)
    }

    func testCoreInfoAndAvailableUpdatesIncludeCoreUpdate() async throws {
        let factsWithCoreUpdate = SupervisorStatusEndpoint.Facts(
            supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.0",
            coreVersionLatest: "2026.12.4",
            image: "example/core", guestAddress: "192.0.2.2", gateway: "192.0.2.1",
            subnet: "192.0.2.0/24", hostname: "test-host", operatingSystem: "macOS 26.2",
            architecture: "aarch64", port: 9999, ssl: false, diskFree: 1, diskTotal: 3,
            diskUsed: 2, healthy: true, internetAvailable: true
        )
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { factsWithCoreUpdate }
        let core = try await data(endpoint, "/core/info")
        XCTAssertEqual(core["version"] as? String, "2026.12.0")
        XCTAssertEqual(core["version_latest"] as? String, "2026.12.4")
        XCTAssertEqual(core["update_available"] as? Bool, true)

        let updates = try await data(endpoint, "/available_updates")
        let list = try XCTUnwrap(updates["available_updates"] as? [[String: Any]])
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0]["update_type"] as? String, "core")
        XCTAssertEqual(list[0]["version_latest"] as? String, "2026.12.4")
        XCTAssertEqual(list[0]["panel_path"] as? String, "/update-available/core")
    }

    func testSupervisorInfoAndAvailableUpdatesIncludeSupervisorUpdate() async throws {
        let factsWithSupervisorUpdate = SupervisorStatusEndpoint.Facts(
            supervisorVersion: "0.1.0",
            supervisorVersionLatest: "0.2.0",
            coreVersion: "2026.12.2",
            image: "example/core", guestAddress: "192.0.2.2", gateway: "192.0.2.1",
            subnet: "192.0.2.0/24", hostname: "test-host", operatingSystem: "macOS 26.2",
            architecture: "aarch64", port: 9999, ssl: false, diskFree: 1, diskTotal: 3,
            diskUsed: 2, healthy: true, internetAvailable: true
        )
        let endpoint = SupervisorStatusEndpoint(timezone: "UTC") { factsWithSupervisorUpdate }
        let supervisor = try await data(endpoint, "/supervisor/info")
        XCTAssertEqual(supervisor["version"] as? String, "0.1.0")
        XCTAssertEqual(supervisor["version_latest"] as? String, "0.2.0")
        XCTAssertEqual(supervisor["update_available"] as? Bool, true)

        let updates = try await data(endpoint, "/available_updates")
        let list = try XCTUnwrap(updates["available_updates"] as? [[String: Any]])
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0]["update_type"] as? String, "supervisor")
        XCTAssertEqual(list[0]["name"] as? String, "macHA")
        XCTAssertEqual(list[0]["version_latest"] as? String, "0.2.0")
        XCTAssertEqual(list[0]["panel_path"] as? String, "/update-available/supervisor")
    }

    func testSupervisorUpdateEndpointValidatesMethodBodyAndErrors() async throws {
        actor Capture {
            var requestedVersions: [String?] = []
            var nextError: Error?
            func setError(_ error: Error?) { nextError = error }
            func record(_ version: String?) throws {
                requestedVersions.append(version)
                if let nextError { throw nextError }
            }
            func versions() -> [String?] { requestedVersions }
        }
        let capture = Capture()
        let endpoint = SupervisorStatusEndpoint(
            timezone: "UTC",
            updateSupervisor: { version in try await capture.record(version) },
            readFacts: { Self.facts }
        )

        // Non-POST rejected
        let getRes = await endpoint.response(to: request("/supervisor/update", method: "GET"))
        XCTAssertEqual(getRes.status, 405)

        // Unknown key rejected
        let badBody = await endpoint.response(
            to: request("/supervisor/update", method: "POST", body: #"{"foo":"bar"}"#))
        XCTAssertEqual(badBody.status, 400)

        // Empty body succeeds
        let okEmpty = await endpoint.response(to: request("/supervisor/update", method: "POST"))
        XCTAssertEqual(okEmpty.status, 200)

        // Explicit version succeeds
        let okVersion = await endpoint.response(
            to: request("/supervisor/update", method: "POST", body: #"{"version":"0.2.0"}"#))
        XCTAssertEqual(okVersion.status, 200)

        // Pre-flight update error maps to 400
        await capture.setError(MachaUpdateError.noUpdateAvailable("0.1.0"))
        let noUpdate = await endpoint.response(to: request("/supervisor/update", method: "POST"))
        XCTAssertEqual(noUpdate.status, 400)

        // Busy lifecycle error maps to 400
        await capture.setError(SupervisorLifecycleError.busy)
        let busy = await endpoint.response(to: request("/supervisor/update", method: "POST"))
        XCTAssertEqual(busy.status, 400)

        let recorded = await capture.versions()
        XCTAssertEqual(recorded.count, 4)
        XCTAssertNil(recorded[0])
        XCTAssertEqual(recorded[1], "0.2.0")
    }

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        XCTAssertEqual(response.status, 200)
        guard case .data(let body) = response.body,
            let outer = try JSONSerialization.jsonObject(with: body) as? [String: Any],
            let data = outer["data"] as? [String: Any]
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    nonisolated private static let facts = SupervisorStatusEndpoint.Facts(
        supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2",
        image: "example/core", guestAddress: "192.0.2.2", gateway: "192.0.2.1",
        subnet: "192.0.2.0/24", hostname: "test-host", operatingSystem: "macOS 26.2",
        architecture: "aarch64", port: 9999, ssl: false, diskFree: 1, diskTotal: 3,
        diskUsed: 2, healthy: true, internetAvailable: false
    )

    private func data(_ endpoint: SupervisorStatusEndpoint, _ path: String) async throws -> [String: Any] {
        let response = await endpoint.response(to: request(path))
        XCTAssertEqual(response.status, 200)
        guard case .data(let body) = response.body,
            let outer = try JSONSerialization.jsonObject(with: body) as? [String: Any],
            let data = outer["data"] as? [String: Any]
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    private func request(_ path: String, method: String = "GET", body: String = "") -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: method, target: path, range: nil, body: Data(body.utf8))
    }
}
