import Foundation
import XCTest

@testable import MachaCore

final class SupervisorV2APITests: XCTestCase {
    private static let facts = SupervisorStatusEndpoint.Facts(
        supervisorVersion: "0.0.0+macha",
        coreVersion: "2026.4.0",
        image: "example/core",
        guestAddress: "192.0.2.2",
        gateway: "192.0.2.1",
        subnet: "192.0.2.0/24",
        hostname: "test-host",
        operatingSystem: "macOS 26.2",
        architecture: "aarch64",
        port: 8123,
        ssl: false,
        diskFree: 10,
        diskTotal: 20,
        diskUsed: 10,
        healthy: true,
        internetAvailable: true
    )

    private struct FakeGuest: SupervisorAppGuest {
        let guestStats: SupervisorAppStats
        func create() async throws {}
        func start() async throws {}
        func wait() async throws -> Int32 {
            try await Task.sleep(for: .seconds(60))
            return 0
        }
        func stop(graceful: Bool) async throws {}
        func address() async throws -> String { "192.0.2.10" }
        func stats() async throws -> SupervisorAppStats { guestStats }
    }

    private func makeRouter(
        directory: URL,
        apps: SupervisorAppsEndpoint? = nil,
        services: SupervisorServicesEndpoint? = nil,
        discovery: SupervisorDiscoveryEndpoint? = nil,
        network: SupervisorNetworkEndpoint? = nil,
        listings: SupervisorBackupListingEndpoint? = nil,
        createBackup: SupervisorBackupCreateEndpoint? = nil,
        restoreBackup: SupervisorBackupRestoreEndpoint? = nil
    ) throws -> SupervisorRouter {
        let logDir = directory.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = directory.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = directory.appendingPathComponent("backups", isDirectory: true)
        for sub in [logDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let status = SupervisorStatusEndpoint(timezone: "UTC") { Self.facts }
        let storage = try SupervisorBackupStorage(directory: backupsDir)
        let logEndpoint = SupervisorLogEndpoint(log: try SupervisorLog(directory: logDir))
        return SupervisorRouter(
            logs: logEndpoint,
            jobs: SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: jobsDir)),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage),
            status: status,
            apps: apps,
            services: services,
            discovery: discovery,
            resolution: SupervisorResolutionEndpoint(),
            security: SupervisorSecurityEndpoint(),
            time: SupervisorTimeEndpoint(status: status),
            host: SupervisorHostEndpoint(logs: logEndpoint, directory: directory),
            network: network
                ?? SupervisorNetworkEndpoint(
                    readVirtualNetwork: {
                        .init(
                            interface: "vmnet", address: "192.0.2.0/24", gateway: "192.0.2.1",
                            dns: "192.0.2.1", internetAvailable: true)
                    },
                    enumerateInterfaces: {
                        [
                            .init(
                                interface: "en0",
                                type: "ethernet",
                                enabled: true,
                                connected: true,
                                primary: true,
                                mac: "aa:bb:cc:dd:ee:ff",
                                ipv4: .init(
                                    method: "auto", address: ["192.168.1.10/24"], nameservers: ["192.168.1.1"],
                                    gateway: "192.168.1.1", ready: true, routeMetric: 100),
                                ipv6: .init(
                                    method: "auto", address: ["fe80::1/64"], nameservers: [], gateway: nil, ready: true)
                            )
                        ]
                    }
                ),
            hardware: SupervisorHardwareEndpoint(),
            platformPlugins: SupervisorPlatformPluginsEndpoint(),
            listings: listings ?? SupervisorBackupListingEndpoint(storage: storage),
            createBackup: createBackup,
            restoreBackup: restoreBackup
        )
    }

    private func req(_ target: String, method: String = "GET", body: String = "") -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: method, target: target, range: nil, body: Data(body.utf8))
    }

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        XCTAssertEqual(response.status, 200)
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected response body")
        }
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(root["result"] as? String, "ok")
        return try XCTUnwrap(root["data"] as? [String: Any])
    }

    func testRouterIsolatesV1AndV2RoutesAndServesSharedRoutes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let router = try makeRouter(directory: dir)

        // Shared routes work on /v2
        for path in [
            "/v2/supervisor/ping", "/v2/info", "/v2/core/info", "/v2/host/info",
            "/v2/os/info", "/v2/time/info", "/v2/hardware/info", "/v2/resolution/info",
            "/v2/security/info", "/v2/jobs/info",
        ] {
            let res = await router.response(to: req(path))
            XCTAssertEqual(res.status, 200, "Expected 200 for \(path)")
        }

        // Bare /v2 returns 404
        let bareV2 = await router.response(to: req("/v2"))
        XCTAssertEqual(bareV2.status, 404)

        // V1-only routes return 404 on /v2
        for path in [
            "/v2/homeassistant/info",
            "/v2/addons",
            "/v2/addons/core_mosquitto/info",
            "/v2/store/addons",
            "/v2/network/interface/en0/info",
            "/v2/app/info",
            "/v2/refresh_updates",
            "/v2/available_updates",
            "/v2/supervisor/available_updates",
        ] {
            let res = await router.response(to: req(path))
            XCTAssertEqual(res.status, 404, "Expected 404 for V1-only route \(path) on V2")
        }

        // V2-only routes return 404 on V1
        for path in [
            "/apps",
            "/apps/status",
            "/apps/core_mosquitto/info",
            "/store/apps",
            "/network/interfaces/en0",
        ] {
            let res = await router.response(to: req(path))
            XCTAssertEqual(res.status, 404, "Expected 404 for V2-only route \(path) on V1")
        }
    }

    func testSupervisorInfoFeatureFlagAndV2FieldOmissions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let router = try makeRouter(directory: dir)

        let v1 = try decodeData(await router.response(to: req("/supervisor/info")))
        let v1Flags = try XCTUnwrap(v1["feature_flags"] as? [String: Bool])
        XCTAssertEqual(v1Flags["supervisor_v2_api"], true)
        XCTAssertNotNil(v1["wait_boot"])
        XCTAssertNotNil(v1["addons"])
        XCTAssertNotNil(v1["addons_repositories"])

        let v2 = try decodeData(await router.response(to: req("/v2/supervisor/info")))
        let v2Flags = try XCTUnwrap(v2["feature_flags"] as? [String: Bool])
        XCTAssertEqual(v2Flags["supervisor_v2_api"], true)
        XCTAssertNil(v2["wait_boot"])
        XCTAssertNil(v2["addons"])
        XCTAssertNil(v2["addons_repositories"])
    }

    func testV2AppsAndStoreEndpoints() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Seed official repository fixture with two apps: one installed, one store-only
        let fixture = dir.appendingPathComponent("fixture", isDirectory: true)
        let installedDir = fixture.appendingPathComponent("demo", isDirectory: true)
        let storeOnlyDir = fixture.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: installedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storeOnlyDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        try Data(
            """
            name: Demo App
            slug: demo
            version: "1.2.0"
            description: Demo description
            arch:
              - aarch64
            image: ghcr.io/example/demo
            """.utf8
        ).write(to: installedDir.appendingPathComponent("config.yaml"))
        try Data(
            """
            name: Other App
            slug: other
            version: "2.0.0"
            description: Other description
            arch:
              - aarch64
            image: ghcr.io/example/other
            """.utf8
        ).write(to: storeOnlyDir.appendingPathComponent("config.yaml"))

        let catalogDir = dir.appendingPathComponent("catalog", isDirectory: true)
        let apps = try SupervisorAppsEndpoint(directory: catalogDir) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: dir.appendingPathComponent("registry", isDirectory: true))
        let dataStore = try SupervisorAppData(directory: dir.appendingPathComponent("app-data", isDirectory: true))
        let appLogs = try SupervisorAppLogs(directory: dir.appendingPathComponent("app-logs", isDirectory: true))
        let appJobsDir = dir.appendingPathComponent("app-jobs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: appJobsDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: appJobsDir)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let sampleStats = SupervisorAppStats(
            cpuPercent: 12.5,
            cpuUsage: 1_500_000,
            cpuSystemUsage: 9_000_000,
            onlineCPUs: 4,
            memoryUsage: 1024,
            memoryLimit: 4096,
            memoryPercent: 25.0,
            networkRx: 100,
            networkTx: 200,
            blkRead: 300,
            blkWrite: 400
        )
        let runtime = SupervisorAppRuntime(
            registry: registry,
            data: dataStore,
            launch: { _, _ in FakeGuest(guestStats: sampleStats) },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) },
            report: { _ in }
        )
        try await runtime.activate()
        await apps.attach(runtime: runtime, jobs: appJobs, logs: appLogs)

        let router = try makeRouter(directory: dir, apps: apps)

        // Install core_demo via V2 store endpoint
        let installRes = await router.response(to: req("/v2/store/apps/core_demo/install", method: "POST"))
        XCTAssertEqual(installRes.status, 200)

        // GET /v2/apps -> {"apps": [...]} without "advanced"
        let appsData = try decodeData(await router.response(to: req("/v2/apps")))
        let appsList = try XCTUnwrap(appsData["apps"] as? [[String: Any]])
        XCTAssertNil(appsData["addons"])
        XCTAssertEqual(appsList.count, 1)
        XCTAssertEqual(appsList[0]["slug"] as? String, "core_demo")
        XCTAssertNil(appsList[0]["advanced"])

        // GET /v2/apps/status -> {"apps": [status]}
        let allStatus = try decodeData(await router.response(to: req("/v2/apps/status")))
        let statusList = try XCTUnwrap(allStatus["apps"] as? [[String: Any]])
        XCTAssertEqual(statusList.count, 1)
        XCTAssertEqual(statusList[0]["slug"] as? String, "core_demo")
        XCTAssertEqual(statusList[0]["name"] as? String, "Demo App")
        XCTAssertEqual(statusList[0]["version"] as? String, "1.2.0")
        XCTAssertEqual(statusList[0]["version_latest"] as? String, "1.2.0")
        XCTAssertEqual(statusList[0]["update_available"] as? Bool, false)
        XCTAssertTrue(statusList[0]["operation"] is NSNull)
        XCTAssertNotNil(statusList[0]["boot"])
        XCTAssertNotNil(statusList[0]["watchdog"])
        XCTAssertNotNil(statusList[0]["ingress_panel"])
        XCTAssertNotNil(statusList[0]["protected"])
        XCTAssertNotNil(statusList[0]["auto_update"])

        // GET /v2/apps/{slug}/status -> installed returns 200, uninstalled returns 404
        let singleStatus = try decodeData(await router.response(to: req("/v2/apps/core_demo/status")))
        XCTAssertEqual(singleStatus["slug"] as? String, "core_demo")
        let missingStatus = await router.response(to: req("/v2/apps/core_other/status"))
        XCTAssertEqual(missingStatus.status, 404)

        // GET /v2/apps/{slug}/info -> installed only (404 for store-only), omits advanced, has operation: null
        let v2Info = try decodeData(await router.response(to: req("/v2/apps/core_demo/info")))
        XCTAssertEqual(v2Info["slug"] as? String, "core_demo")
        XCTAssertNil(v2Info["advanced"])
        XCTAssertTrue(v2Info["operation"] is NSNull)
        let v2StoreOnlyInfo = await router.response(to: req("/v2/apps/core_other/info"))
        XCTAssertEqual(v2StoreOnlyInfo.status, 404)
        // V1 still falls back to store details for uninstalled app
        let v1StoreOnlyInfo = await router.response(to: req("/addons/core_other/info"))
        XCTAssertEqual(v1StoreOnlyInfo.status, 200)

        // GET /v2/apps/{slug}/stats vs V1 /addons/{slug}/stats
        let v1Stats = try decodeData(await router.response(to: req("/addons/core_demo/stats")))
        XCTAssertNotNil(v1Stats["cpu_percent"])
        XCTAssertNil(v1Stats["cpu_usage"])
        let v2Stats = try decodeData(await router.response(to: req("/v2/apps/core_demo/stats")))
        XCTAssertNil(v2Stats["cpu_percent"])
        XCTAssertNotNil(v2Stats["cpu_usage"])
        XCTAssertNotNil(v2Stats["cpu_system_usage"])
        XCTAssertNotNil(v2Stats["online_cpus"])

        // GET /v2/store and /v2/store/apps and /v2/store/apps/{slug}
        let v2Store = try decodeData(await router.response(to: req("/v2/store")))
        XCTAssertNil(v2Store["addons"])
        let storeApps = try XCTUnwrap(v2Store["apps"] as? [[String: Any]])
        XCTAssertEqual(storeApps.count, 2)
        XCTAssertNil(storeApps[0]["advanced"])
        XCTAssertNotNil(v2Store["repositories"])

        let v2StoreApps = try decodeData(await router.response(to: req("/v2/store/apps")))
        XCTAssertEqual((v2StoreApps["apps"] as? [[String: Any]])?.count, 2)

        let v2StoreAppDetails = try decodeData(await router.response(to: req("/v2/store/apps/core_other")))
        XCTAssertEqual(v2StoreAppDetails["slug"] as? String, "core_other")
        XCTAssertNil(v2StoreAppDetails["advanced"])
    }

    func testV2NetworkEndpoints() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let router = try makeRouter(directory: dir)

        // GET /v2/network/info returns V2 interface struct
        let v2Info = try decodeData(await router.response(to: req("/v2/network/info")))
        let interfaces = try XCTUnwrap(v2Info["interfaces"] as? [[String: Any]])
        XCTAssertEqual(interfaces.count, 1)
        let iface = interfaces[0]
        XCTAssertEqual(iface["name"] as? String, "en0")
        XCTAssertNil(iface["interface"])
        XCTAssertEqual(iface["type"] as? String, "ethernet")
        XCTAssertEqual(iface["mac"] as? String, "aa:bb:cc:dd:ee:ff")
        XCTAssertTrue(iface["path"] is NSNull)
        XCTAssertEqual(iface["primary"] as? Bool, true)

        let state = try XCTUnwrap(iface["state"] as? [String: Any])
        XCTAssertEqual(state["connected"] as? Bool, true)
        XCTAssertTrue(state["wifi"] is NSNull)
        let stateV4 = try XCTUnwrap(state["ipv4"] as? [String: Any])
        XCTAssertEqual(stateV4["addresses"] as? [String], ["192.168.1.10/24"])
        XCTAssertEqual(stateV4["gateway"] as? String, "192.168.1.1")
        XCTAssertEqual(stateV4["nameservers"] as? [String], ["192.168.1.1"])
        XCTAssertEqual(stateV4["ready"] as? Bool, true)

        let config = try XCTUnwrap(iface["config"] as? [String: Any])
        XCTAssertEqual(config["enabled"] as? Bool, true)
        XCTAssertEqual(config["mdns"] as? String, "default")
        XCTAssertEqual(config["llmnr"] as? String, "default")
        let configV4 = try XCTUnwrap(config["ipv4"] as? [String: Any])
        XCTAssertEqual(configV4["method"] as? String, "auto")
        XCTAssertEqual(configV4["addresses"] as? [String], ["192.168.1.10/24"])
        XCTAssertEqual(configV4["route_metric"] as? Int, 100)
        let configV6 = try XCTUnwrap(config["ipv6"] as? [String: Any])
        XCTAssertEqual(configV6["addr_gen_mode"] as? String, "default")
        XCTAssertEqual(configV6["ip6_privacy"] as? String, "default")

        // GET /v2/network/interfaces/en0
        let single = try decodeData(await router.response(to: req("/v2/network/interfaces/en0")))
        XCTAssertEqual(single["name"] as? String, "en0")

        // "default" alias is NOT supported in V2
        let defaultRes = await router.response(to: req("/v2/network/interfaces/default"))
        XCTAssertEqual(defaultRes.status, 404)

        // PUT /v2/network/interfaces/{name}/config
        let putConfig = await router.response(to: req("/v2/network/interfaces/en0/config", method: "PUT", body: "{}"))
        XCTAssertEqual(putConfig.status, 400)
        let postConfig = await router.response(to: req("/v2/network/interfaces/en0/config", method: "POST", body: "{}"))
        XCTAssertEqual(postConfig.status, 405)
        let missingConfig = await router.response(
            to: req("/v2/network/interfaces/en99/config", method: "PUT", body: "{}"))
        XCTAssertEqual(missingConfig.status, 404)

        // GET /v2/network/interfaces/{name}/accesspoints
        let apRes = await router.response(to: req("/v2/network/interfaces/en0/accesspoints"))
        XCTAssertEqual(apRes.status, 400)
    }

    func testV2BackupsListingAndRequestSchemas() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backupsDir = dir.appendingPathComponent("test-backups", isDirectory: true)
        let backupJobsDir = dir.appendingPathComponent("backup-jobs", isDirectory: true)
        try FileManager.default.createDirectory(
            at: backupsDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: backupJobsDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let storage = try SupervisorBackupStorage(directory: backupsDir)
        let slug = "a1b2c3d4"
        let seedJob = UUID()
        let workspace = try await storage.createWorkspace(job: seedJob, slug: slug, location: .local)
        let output = workspace.appendingPathComponent("output")
        let archive = output.appendingPathComponent("archive.tar")
        let payload = Data("fixture".utf8)
        try payload.write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        let document = Data(
            """
            {"slug":"\(slug)","name":"Test","date":"2026-04-01T00:00:00+00:00","type":"partial","compressed":true,"protected":false,"homeassistant":{"version":"2026.4.0","exclude_database":false},"folders":[]}
            """.utf8)
        let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document)
        let maxBytes = UInt64(payload.count + 1000)
        let seal = try SupervisorRestorePipeline.seal(output, maximumBytes: maxBytes)
        let inspection = SupervisorBackupMetadataInspector.Result(metadata: metadata, document: document, seal: seal)
        try await storage.publishInspected(
            job: seedJob, provisional: slug, location: .local,
            inspection: inspection, maxArchiveBytes: maxBytes)

        let jobs = try SupervisorJobs(directory: backupJobsDir)
        let createEndpoint = SupervisorBackupCreateEndpoint { _ in
            var job = try await jobs.start(.backup)
            job = try await jobs.succeed(job.id, reference: slug)
            return job
        }
        let restoreEndpoint = SupervisorBackupRestoreEndpoint { _, _ in
            var job = try await jobs.start(.restore)
            job = try await jobs.succeed(job.id, reference: slug)
            return job
        }
        let router = try makeRouter(
            directory: dir,
            listings: SupervisorBackupListingEndpoint(storage: storage),
            createBackup: createEndpoint,
            restoreBackup: restoreEndpoint
        )

        // GET /v2/backups uses content.apps
        let v2List = try decodeData(await router.response(to: req("/v2/backups")))
        let v2Backups = try XCTUnwrap(v2List["backups"] as? [[String: Any]])
        XCTAssertEqual(v2Backups.count, 1)
        let v2Content = try XCTUnwrap(v2Backups[0]["content"] as? [String: Any])
        XCTAssertNotNil(v2Content["apps"])
        XCTAssertNil(v2Content["addons"])

        // GET /backups/info and /v2/backups/info include days_until_stale
        let v1InfoList = try decodeData(await router.response(to: req("/backups/info")))
        XCTAssertEqual(v1InfoList["days_until_stale"] as? Int, 30)
        let v1SummaryContent = try XCTUnwrap(
            (v1InfoList["backups"] as? [[String: Any]])?.first?["content"] as? [String: Any])
        XCTAssertNotNil(v1SummaryContent["addons"])

        let v2InfoList = try decodeData(await router.response(to: req("/v2/backups/info")))
        XCTAssertEqual(v2InfoList["days_until_stale"] as? Int, 30)
        let v2SummaryContent = try XCTUnwrap(
            (v2InfoList["backups"] as? [[String: Any]])?.first?["content"] as? [String: Any])
        XCTAssertNotNil(v2SummaryContent["apps"])
        XCTAssertNil(v2SummaryContent["addons"])

        // GET /v2/backups/{slug}/info uses top-level apps
        let v2Details = try decodeData(await router.response(to: req("/v2/backups/\(slug)/info")))
        XCTAssertNotNil(v2Details["apps"])
        XCTAssertNil(v2Details["addons"])

        // POST /v2/backups/new/partial accepts "apps": [] and "apps": "ALL" and rejects "addons"
        let v2CreateOK = await router.response(
            to: req(
                "/v2/backups/new/partial", method: "POST",
                body: #"{"name":"B1","homeassistant":true,"apps":[]}"#
            ))
        XCTAssertEqual(v2CreateOK.status, 200)
        let v2CreateAll = await router.response(
            to: req(
                "/v2/backups/new/partial", method: "POST",
                body: #"{"name":"B1","homeassistant":true,"apps":"ALL"}"#
            ))
        XCTAssertEqual(v2CreateAll.status, 200)
        let v2CreateBad = await router.response(
            to: req(
                "/v2/backups/new/partial", method: "POST",
                body: #"{"name":"B1","homeassistant":true,"addons":[]}"#
            ))
        XCTAssertEqual(v2CreateBad.status, 400)
        let v2CreateAllBad = await router.response(
            to: req(
                "/v2/backups/new/partial", method: "POST",
                body: #"{"name":"B1","homeassistant":true,"addons":"ALL"}"#
            ))
        XCTAssertEqual(v2CreateAllBad.status, 400)
        let v1CreateBad = await router.response(
            to: req(
                "/backups/new/partial", method: "POST",
                body: #"{"name":"B1","homeassistant":true,"apps":[]}"#
            ))
        XCTAssertEqual(v1CreateBad.status, 400)

        // POST /v2/backups/{slug}/restore/partial accepts "apps": [] and rejects "addons": []
        let v2RestoreOK = await router.response(
            to: req(
                "/v2/backups/\(slug)/restore/partial", method: "POST",
                body: #"{"homeassistant":true,"apps":[]}"#
            ))
        XCTAssertEqual(v2RestoreOK.status, 200)
        let v2RestoreBad = await router.response(
            to: req(
                "/v2/backups/\(slug)/restore/partial", method: "POST",
                body: #"{"homeassistant":true,"addons":[]}"#
            ))
        XCTAssertEqual(v2RestoreBad.status, 400)
        let v1RestoreBad = await router.response(
            to: req(
                "/backups/\(slug)/restore/partial", method: "POST",
                body: #"{"homeassistant":true,"apps":[]}"#
            ))
        XCTAssertEqual(v1RestoreBad.status, 400)
    }

    func testV2ServicesDiscoveryAndPlatformPluginStats() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let runningRecord = SupervisorAppRecord(
            slug: "core_mosquitto",
            image: "ghcr.io/example/mosquitto",
            imageDigest: "sha256:" + String(repeating: "a", count: 64),
            version: "1.0.0",
            options: Data("{}".utf8),
            services: [.init(service: "mqtt", role: .provide)],
            discovery: ["mqtt"],
            state: .running
        )
        let services = SupervisorServicesEndpoint(
            directory: dir.appendingPathComponent("services", isDirectory: true),
            installedApps: { [runningRecord] }
        )
        let discovery = SupervisorDiscoveryEndpoint(
            directory: dir.appendingPathComponent("discovery", isDirectory: true),
            installedApps: { [runningRecord] }
        )
        let router = try makeRouter(directory: dir, services: services, discovery: discovery)

        // Register mqtt service
        let setService = await services.response(
            to: req("/services/mqtt", method: "POST", body: #"{"host":"core-mosquitto","port":1883}"#),
            appSlug: "core_mosquitto"
        )
        XCTAssertEqual(setService.status, 200)

        let v1Service = try decodeData(await router.response(to: req("/services/mqtt")))
        XCTAssertEqual(v1Service["addon"] as? String, "core_mosquitto")
        XCTAssertNil(v1Service["app"])

        let v2Service = try decodeData(await router.response(to: req("/v2/services/mqtt")))
        XCTAssertEqual(v2Service["app"] as? String, "core_mosquitto")
        XCTAssertNil(v2Service["addon"])

        // Register discovery message
        let postDisc = await discovery.response(
            to: req("/discovery", method: "POST", body: #"{"service":"mqtt","config":{"host":"core-mosquitto"}}"#),
            appSlug: "core_mosquitto"
        )
        let discUUID = try XCTUnwrap(try decodeData(postDisc)["uuid"] as? String)

        let v2DiscList = try decodeData(await router.response(to: req("/v2/discovery")))
        let v2DiscItems = try XCTUnwrap(v2DiscList["discovery"] as? [[String: Any]])
        XCTAssertEqual(v2DiscItems.count, 1)
        XCTAssertEqual(v2DiscItems[0]["app"] as? String, "core_mosquitto")
        XCTAssertNil(v2DiscItems[0]["addon"])

        let v2DiscSingle = try decodeData(await router.response(to: req("/v2/discovery/\(discUUID)")))
        XCTAssertEqual(v2DiscSingle["app"] as? String, "core_mosquitto")
        XCTAssertNil(v2DiscSingle["addon"])

        // Platform plugin stats omit cpu_percent in V2 and include cpu_usage / cpu_system_usage / online_cpus
        for plugin in ["dns", "audio", "cli", "multicast", "observer"] {
            let v1Stats = try decodeData(await router.response(to: req("/\(plugin)/stats")))
            XCTAssertNotNil(v1Stats["cpu_percent"])
            XCTAssertNil(v1Stats["cpu_usage"])

            let v2Stats = try decodeData(await router.response(to: req("/v2/\(plugin)/stats")))
            XCTAssertNil(v2Stats["cpu_percent"])
            XCTAssertNotNil(v2Stats["cpu_usage"])
            XCTAssertNotNil(v2Stats["cpu_system_usage"])
            XCTAssertNotNil(v2Stats["online_cpus"])
        }
    }

    func testV2HostDiskUsageTerminology() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let router = try makeRouter(directory: dir)

        let v1 = try decodeData(await router.response(to: req("/host/disks/default/usage")))
        let v1Children = try XCTUnwrap(v1["children"] as? [[String: Any]])
        let v1IDs = v1Children.compactMap { $0["id"] as? String }
        XCTAssertTrue(v1IDs.contains("addons_data"))
        XCTAssertTrue(v1IDs.contains("addons_config"))
        XCTAssertFalse(v1IDs.contains("apps_data"))

        let v2 = try decodeData(await router.response(to: req("/v2/host/disks/default/usage")))
        let v2Children = try XCTUnwrap(v2["children"] as? [[String: Any]])
        let v2IDs = v2Children.compactMap { $0["id"] as? String }
        XCTAssertTrue(v2IDs.contains("apps_data"))
        XCTAssertTrue(v2IDs.contains("apps_config"))
        XCTAssertFalse(v2IDs.contains("addons_data"))
    }

    func testAppGatewayV2RoutingAndAuthorization() async throws {
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1",
            port: 0,
            guest: "127.0.0.1",
            token: token,
            slug: "core_demo",
            supervisorAPI: true,
            supervisorRole: .manager,
            homeAssistantAPI: true,
            services: [.init(service: "mqtt", role: .need)],
            discovery: ["mqtt"],
            coreHandler: { request in
                SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"result":"ok","data":{"core_path":"\#(request.target)"}}"#.utf8))
            },
            servicesHandler: { request in
                let (_, version) = SupervisorAppGateway.stripVersion(request)
                let key = version == .v2 ? "app" : "addon"
                return SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"result":"ok","data":{"\#(key)":"core_mosquitto"}}"#.utf8))
            },
            selfInfoHandler: { request in
                let version = request.target.hasPrefix("/v2/") ? "v2" : "v1"
                return SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"result":"ok","data":{"version":"\#(version)"}}"#.utf8))
            },
            selfOptionsHandler: { _ in
                SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"result":"ok","data":{"k":"v"}}"#.utf8))
            },
            handler: { request in
                SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"result":"ok","data":{"target":"\#(request.target)"}}"#.utf8))
            }
        )
        defer { Task { try? await gateway.stop() } }
        let gatewayPort = await gateway.port
        let port = try XCTUnwrap(gatewayPort)

        func send(_ path: String) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return (http.statusCode, json)
        }

        // /v2/apps/self/info & /v2/apps/self/options/config
        let (selfInfoStatus, selfInfoBody) = try await send("/v2/apps/self/info")
        XCTAssertEqual(selfInfoStatus, 200)
        XCTAssertEqual((selfInfoBody["data"] as? [String: Any])?["version"] as? String, "v2")

        let (selfOptsStatus, _) = try await send("/v2/apps/self/options/config")
        XCTAssertEqual(selfOptsStatus, 200)

        // V1-only /v2/addons/self/info rejected
        let (v2AddonsSelfStatus, _) = try await send("/v2/addons/self/info")
        XCTAssertEqual(v2AddonsSelfStatus, 403)

        // /v2/core/api/states permitted, /v2/homeassistant/api/states rejected
        let (v2CoreStatus, v2CoreBody) = try await send("/v2/core/api/states")
        XCTAssertEqual(v2CoreStatus, 200)
        XCTAssertEqual((v2CoreBody["data"] as? [String: Any])?["core_path"] as? String, "/api/states")

        let (v2HAStatus, _) = try await send("/v2/homeassistant/api/states")
        XCTAssertEqual(v2HAStatus, 403)

        // /v2/apps forwards with /v2 prefix preserved to Supervisor router
        let (v2AppsStatus, v2AppsBody) = try await send("/v2/apps")
        XCTAssertEqual(v2AppsStatus, 200)
        XCTAssertEqual((v2AppsBody["data"] as? [String: Any])?["target"] as? String, "/v2/apps")
    }
}
