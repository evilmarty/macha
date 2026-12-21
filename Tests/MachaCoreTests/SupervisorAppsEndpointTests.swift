import Foundation
import XCTest

@testable import MachaCore

private actor EndpointAppGuest: SupervisorAppGuest {
    private let statsValue: SupervisorAppStats
    private var continuation: CheckedContinuation<Int32, any Error>?
    private var finished = false
    private(set) var stdinWrites: [Data] = []

    init(stats: SupervisorAppStats = .zero) {
        self.statsValue = stats
    }

    func create() async throws {}
    func start() async throws {}

    func wait() async throws -> Int32 {
        if finished { return 0 }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func stop(graceful: Bool) async throws {
        finished = true
        continuation?.resume(returning: 0)
        continuation = nil
    }

    func address() async throws -> String { "192.0.2.1" }
    func stats() async throws -> SupervisorAppStats { statsValue }
    func writeStdin(_ data: Data) async throws { stdinWrites.append(data) }
}

private actor GitCallRecorder {
    private var calls: [[String]] = []
    func record(_ args: [String]) { calls.append(args) }
    func all() -> [[String]] { calls }
}

private actor PanelNotifications {
    private var values: [String] = []
    private var failNext = false
    func failOnce() { failNext = true }
    func add(_ slug: String, _ enabled: Bool) throws {
        if failNext {
            failNext = false
            throw SupervisorPanelNotificationError()
        }
        values.append("\(slug):\(enabled)")
    }
    func all() -> [String] { values }
}

final class SupervisorAppsEndpointTests: XCTestCase {
    func testIngressPanelOptionsPersistAndSynchronize() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        let source = fixture.appendingPathComponent("editor")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        try Data(
            """
            name: Editor
            slug: editor
            version: "1"
            arch: [aarch64]
            image: ghcr.io/example/app
            ingress: true
            panel_icon: mdi:wrench
            panel_admin: false
            schema:
              key: str?
            """.utf8
        ).write(to: source.appendingPathComponent("config.yaml"))
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        let ingress = SupervisorIngress { _ in nil }
        let notifications = PanelNotifications()
        try await runtime.activate()
        await ingress.attach(runtime)
        await endpoint.attach(
            runtime: runtime, jobs: appJobs, logs: logs, ingress: ingress,
            notifyPanel: { slug, enabled in try await notifications.add(slug, enabled) })
        let install = await endpoint.response(to: request("/store/addons/core_editor/install", method: "POST"))
        XCTAssertEqual(install.status, 200)
        await notifications.failOnce()
        let failedPush = await endpoint.response(
            to: request(
                "/addons/core_editor/options", method: "POST",
                body: #"{"ingress_panel":true,"options":{"key":"value"}}"#
            ))
        XCTAssertEqual(failedPush.status, 502)
        let afterFailure = try await registry.get("core_editor")
        XCTAssertEqual(afterFailure?.ingress?.panel, true)
        let enable = await endpoint.response(
            to: request(
                "/addons/core_editor/options", method: "POST",
                body: #"{"ingress_panel":true,"options":{"key":"value"}}"#
            ))
        XCTAssertEqual(enable.status, 200)
        let detail = await endpoint.response(to: request("/addons/core_editor/info"))
        let details = try XCTUnwrap(try data(detail)["data"] as? [String: Any])
        XCTAssertEqual(details["ingress_panel"] as? Bool, true)
        let saved = try await registry.get("core_editor")
        XCTAssertEqual(saved?.ingress?.panel, true)
        XCTAssertEqual(saved?.ingress?.title, "Editor")
        XCTAssertEqual(saved?.ingress?.icon, "mdi:wrench")
        XCTAssertEqual(
            try PropertyListDecoder().decode(
                SupervisorAppRecord.self,
                from: PropertyListEncoder().encode(XCTUnwrap(saved))),
            saved)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: XCTUnwrap(saved?.options)) as? [String: String],
            ["key": "value"])
        let invalid = await endpoint.response(
            to: request(
                "/addons/core_editor/options", method: "POST", body: #"{"ingress_panel":"true"}"#
            ))
        XCTAssertEqual(invalid.status, 400)
        try Data(
            """
            name: Editor
            slug: editor
            version: "2"
            arch: [aarch64]
            image: ghcr.io/example/app
            ingress: true
            panel_title: Updated editor
            panel_icon: mdi:pencil
            panel_admin: false
            schema:
              key: str?
            """.utf8
        ).write(to: directory.appendingPathComponent("catalog/repositories/core/editor/config.yaml"))
        let update = await endpoint.response(to: request("/store/addons/core_editor/update", method: "POST"))
        XCTAssertEqual(update.status, 200)
        let updated = try await registry.get("core_editor")
        XCTAssertEqual(updated?.ingress?.panel, true)
        XCTAssertEqual(updated?.ingress?.title, "Updated editor")
        XCTAssertEqual(updated?.ingress?.icon, "mdi:pencil")
        XCTAssertEqual(updated?.options, saved?.options)
        let disable = await endpoint.response(
            to: request(
                "/addons/core_editor/options", method: "POST", body: #"{"ingress_panel":false}"#
            ))
        XCTAssertEqual(disable.status, 200)
        let disabled = try await registry.get("core_editor")
        XCTAssertEqual(disabled?.ingress?.panel, false)
        XCTAssertEqual(disabled?.options, saved?.options)
        let enableAgain = await endpoint.response(
            to: request(
                "/addons/core_editor/options", method: "POST", body: #"{"ingress_panel":true}"#
            ))
        XCTAssertEqual(enableAgain.status, 200)
        let uninstall = await endpoint.response(to: request("/addons/core_editor/uninstall", method: "POST"))
        XCTAssertEqual(uninstall.status, 200)
        let sent = await notifications.all()
        XCTAssertEqual(
            sent,
            [
                "core_editor:true", "core_editor:false", "core_editor:true",
                "core_editor:false", "core_editor:true", "core_editor:false",
            ])
        try await runtime.suspend()
    }

    func testInstalledAppLifecycleAndLogsThroughSupervisorAPI() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        let source = fixture.appendingPathComponent("example")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        try Data(
            """
            name: Example
            slug: example
            version: "1"
            arch: [aarch64]
            image: ghcr.io/example/app
            schema:
              key: str?
            """.utf8
        ).write(to: source.appendingPathComponent("config.yaml"))
        let unsupported = fixture.appendingPathComponent("unsupported")
        try FileManager.default.createDirectory(at: unsupported, withIntermediateDirectories: false)
        try Data(
            """
            name: Unsupported
            slug: unsupported
            version: "1"
            arch: [aarch64]
            image: ghcr.io/example/app
            hassio_role: sensitive-example
            """.utf8
        ).write(to: unsupported.appendingPathComponent("config.yaml"))
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("app-logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let supervisorLog = try SupervisorLog(directory: directory.appendingPathComponent("supervisor-log"))
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(
            runtime: runtime, jobs: appJobs, logs: logs,
            report: { message in
                do { try supervisorLog.record(message) } catch { XCTFail("Unable to record app metadata rejection") }
            })

        let rejected = await endpoint.response(to: request("/store/addons/core_unsupported/install", method: "POST"))
        XCTAssertEqual(rejected.status, 400)
        let rejectionLog = try supervisorLog.read()
        XCTAssertTrue(rejectionLog.contains("App core_unsupported install rejected"))
        XCTAssertFalse(rejectionLog.contains("sensitive-example"))

        let install = await endpoint.response(to: request("/store/addons/core_example/install", method: "POST"))
        XCTAssertEqual(install.status, 200)
        let list = await endpoint.response(to: request("/addons"))
        let listed = try XCTUnwrap(try data(list)["data"] as? [String: Any])
        let installed = try XCTUnwrap(listed["addons"] as? [[String: Any]])
        XCTAssertEqual(installed.first?["slug"] as? String, "core_example")
        XCTAssertEqual(installed.first?["state"] as? String, "stopped")
        XCTAssertEqual(installed.first?["detached"] as? Bool, false)
        let validate = await endpoint.response(
            to: request(
                "/addons/core_example/options/validate", method: "POST", body: #"{"key":"preview"}"#
            ))
        XCTAssertEqual(validate.status, 200)
        let validation = try XCTUnwrap(try data(validate)["data"] as? [String: Any])
        XCTAssertEqual(validation["valid"] as? Bool, true)
        XCTAssertEqual(validation["message"] as? String, "")
        XCTAssertEqual(validation["pwned"] as? Bool, false)
        let invalidValidation = await endpoint.response(
            to: request(
                "/addons/core_example/options/validate", method: "POST", body: #"{"key":42}"#
            ))
        XCTAssertEqual(invalidValidation.status, 200)
        let invalidResult = try XCTUnwrap(try data(invalidValidation)["data"] as? [String: Any])
        XCTAssertEqual(invalidResult["valid"] as? Bool, false)
        XCTAssertEqual(invalidResult["message"] as? String, "Invalid app option: key.")
        XCTAssertEqual(invalidResult["pwned"] as? Bool, false)
        let emptyValidation = await endpoint.response(
            to: request(
                "/addons/core_example/options/validate", method: "POST", body: "{}"
            ))
        XCTAssertEqual(emptyValidation.status, 200)
        XCTAssertEqual((try data(emptyValidation)["data"] as? [String: Any])?["valid"] as? Bool, true)
        let malformedValidation = await endpoint.response(
            to: request(
                "/addons/core_example/options/validate", method: "POST", body: "[]"
            ))
        XCTAssertEqual(malformedValidation.status, 400)
        let missingValidation = await endpoint.response(
            to: request(
                "/addons/core_missing/options/validate", method: "POST", body: "{}"
            ))
        XCTAssertEqual(missingValidation.status, 404)
        let beforeOptions = try await registry.get("core_example")
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: try XCTUnwrap(beforeOptions?.options)) as? [String: String], [:])
        let start = await endpoint.response(to: request("/addons/core_example/start", method: "POST"))
        XCTAssertEqual(start.status, 200)
        let options = await endpoint.response(
            to: request(
                "/addons/core_example/options", method: "POST", body: #"{"options":{"key":"value"}}"#
            ))
        XCTAssertEqual(options.status, 200)
        let invalidOptions = await endpoint.response(
            to: request(
                "/addons/core_example/options", method: "POST", body: #"{"options":{"key":42}}"#
            ))
        XCTAssertEqual(invalidOptions.status, 400)
        let detail = await endpoint.response(to: request("/addons/core_example/info"))
        let details = try XCTUnwrap(try data(detail)["data"] as? [String: Any])
        XCTAssertEqual(details["state"] as? String, "started")
        XCTAssertNotNil(details["rating"] as? Int)
        XCTAssertEqual(details["hassio_role"] as? String, "default")
        XCTAssertEqual((details["options"] as? [String: String])?["key"], "value")
        let savedRecord = try await registry.get("core_example")
        let currentRecord = try XCTUnwrap(savedRecord)
        let selfOptions = await endpoint.selfOptions(for: currentRecord)
        let exposedOptions = try XCTUnwrap(try data(selfOptions)["data"] as? [String: String])
        XCTAssertEqual(exposedOptions, ["key": "value"])
        let schema = try XCTUnwrap(details["schema"] as? [[String: Any]])
        XCTAssertEqual(schema.first?["name"] as? String, "key")
        let unchanged = await endpoint.response(to: request("/store/addons/core_example/update", method: "POST"))
        XCTAssertEqual(unchanged.status, 409)
        try Data(
            """
            name: Example
            slug: example
            version: "2"
            arch: [aarch64]
            image: ghcr.io/example/app
            schema:
              key: int?
            """.utf8
        ).write(to: directory.appendingPathComponent("catalog/repositories/core/example/config.yaml"))
        let currentOptions = await endpoint.response(
            to: request(
                "/addons/core_example/options", method: "POST", body: #"{"options":{"key":"value"}}"#
            ))
        XCTAssertEqual(currentOptions.status, 200)
        let currentValidation = await endpoint.response(
            to: request(
                "/addons/core_example/options/validate", method: "POST", body: "{}"
            ))
        XCTAssertEqual(currentValidation.status, 200)
        XCTAssertEqual((try data(currentValidation)["data"] as? [String: Any])?["valid"] as? Bool, true)
        let changedSchemaValidation = await endpoint.response(
            to: request(
                "/addons/core_example/options/validate", method: "POST", body: #"{"key":42}"#
            ))
        XCTAssertEqual(changedSchemaValidation.status, 200)
        XCTAssertEqual((try data(changedSchemaValidation)["data"] as? [String: Any])?["valid"] as? Bool, false)
        let incompatible = await endpoint.response(to: request("/store/addons/core_example/update", method: "POST"))
        XCTAssertEqual(incompatible.status, 400)
        try Data(
            """
            name: Example
            slug: example
            version: "2"
            arch: [aarch64]
            image: ghcr.io/example/app
            schema:
              key: str?
            """.utf8
        ).write(to: directory.appendingPathComponent("catalog/repositories/core/example/config.yaml"))
        let update = await endpoint.response(to: request("/store/addons/core_example/update", method: "POST"))
        XCTAssertEqual(update.status, 200)
        let updated = try await registry.get("core_example")
        XCTAssertEqual(updated?.version, "2")
        XCTAssertEqual(updated?.state, .running)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: try XCTUnwrap(updated?.options)) as? [String: String],
            ["key": "value"])
        let store = try await logs.store(for: "core_example")
        try store.write(Data("app output\n".utf8))
        let output = await endpoint.response(to: request("/addons/core_example/logs"))
        guard case .data(let bytes) = output.body else { return XCTFail("Expected log data") }
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "app output\n")
        let follow = await endpoint.response(to: request("/addons/core_example/logs/follow?lines=100"))
        XCTAssertEqual(follow.status, 200)
        guard case .stream(let stream) = follow.body else { return XCTFail("Expected app log stream") }
        var iterator = stream.makeAsyncIterator()
        let initial = try await iterator.next()
        XCTAssertEqual(initial, Data("app output\n".utf8))
        try store.write(Data("new output\n".utf8))
        let next = try await iterator.next()
        XCTAssertEqual(next, Data("new output\n".utf8))
        let latest = await endpoint.response(to: request("/addons/core_example/logs/latest?lines=2"))
        XCTAssertEqual(latest.status, 200)
        guard case .data(let latestBytes) = latest.body else { return XCTFail("Expected latest log data") }
        XCTAssertEqual(String(decoding: latestBytes, as: UTF8.self), "app output\nnew output\n")
        let cursor = try XCTUnwrap(follow.headers["x-first-cursor"])
        let ranged = await endpoint.response(
            to: SupervisorHTTPRequest(
                method: "GET", target: "/addons/core_example/logs", range: "entries=\(cursor):1:1", body: Data()
            ))
        XCTAssertEqual(ranged.status, 200)
        guard case .data(let rangedBytes) = ranged.body else { return XCTFail("Expected paged log data") }
        XCTAssertEqual(String(decoding: rangedBytes, as: UTF8.self), "new output\n")
        let badQuery = await endpoint.response(to: request("/addons/core_example/logs?invalid=1"))
        XCTAssertEqual(badQuery.status, 400)
        let uninstall = await endpoint.response(
            to: request(
                "/addons/core_example/uninstall", method: "POST", body: #"{"remove_config":true}"#
            ))
        XCTAssertEqual(uninstall.status, 200)
        let removed = try await registry.get("core_example")
        XCTAssertNil(removed)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("data/core_example").path))
        try await runtime.suspend()
    }

    func testInstalledAppsAreEmptyAndOfficialRepositoryIsListed() async throws {
        let endpoint = try makeEndpoint()

        let apps = await endpoint.response(to: request("/addons"))
        XCTAssertEqual(apps.status, 200)
        let appsData = try XCTUnwrap(try data(apps)["data"] as? [String: Any])
        XCTAssertEqual(appsData["addons"] as? [String], [])
        let emptyObject = await endpoint.response(to: request("/addons", body: "{}"))
        XCTAssertEqual(emptyObject.status, 200)

        let repositories = await endpoint.response(to: request("/store/repositories"))
        XCTAssertEqual(repositories.status, 200)
        let data = try data(repositories)
        let list = try XCTUnwrap(data["data"] as? [[String: Any]])
        XCTAssertEqual(list.first?["slug"] as? String, "core")
        XCTAssertEqual(list.first?["source"] as? String, "https://github.com/home-assistant/apps")
    }

    func testRepositoryAdditionRejectsLocalAndUnsupportedSchemes() async throws {
        let endpoint = try makeEndpoint()
        for repository in ["file:///tmp/apps", "https://user:password@example.com/apps"] {
            let response = await endpoint.response(
                to: request(
                    "/store/repositories", method: "POST",
                    body: #"{"repository":"\#(repository)"}"#
                ))
            XCTAssertEqual(response.status, 400)
        }
    }

    func testRepositoryDeletionAcceptsEmptyJSONFromHomeAssistant() async throws {
        let endpoint = try makeEndpoint()
        for body in ["", "{}"] {
            let response = await endpoint.response(
                to: request(
                    "/store/repositories/12345678", method: "DELETE", body: body
                ))
            XCTAssertEqual(response.status, 404)
        }
        let invalid = await endpoint.response(
            to: request(
                "/store/repositories/12345678", method: "DELETE", body: #"{"unexpected":true}"#
            ))
        XCTAssertEqual(invalid.status, 400)
    }

    func testReconcileRepositoriesPersistsChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        try Data("name: Example\nurl: https://example.com/apps\nmaintainer: Example\n".utf8)
            .write(to: fixture.appendingPathComponent("repository.yaml"))
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("apps")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let first = "https://example.com/first"
        let second = "https://example.com/second"
        try await endpoint.reconcileRepositories([first])
        let listed = await endpoint.response(to: request("/store/repositories"))
        let repositories = try XCTUnwrap(try data(listed)["data"] as? [[String: Any]])
        XCTAssertTrue(repositories.contains { $0["source"] as? String == first })
        let added = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/second"}"#
            ))
        XCTAssertEqual(added.status, 200)
        try await endpoint.reconcileRepositories([second])
        let after = await endpoint.response(to: request("/store/repositories"))
        let remaining = try XCTUnwrap(try data(after)["data"] as? [[String: Any]])
        XCTAssertFalse(remaining.contains { $0["source"] as? String == first })
        XCTAssertTrue(remaining.contains { $0["source"] as? String == second })
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("apps/repositories.plist").path))
    }

    func testRouterDispatchesAppRoutesToCatalog() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logsDirectory = directory.appendingPathComponent("logs")
        let jobsDirectory = directory.appendingPathComponent("jobs")
        let backupsDirectory = directory.appendingPathComponent("backups")
        for path in [logsDirectory, jobsDirectory, backupsDirectory] {
            try FileManager.default.createDirectory(
                at: path, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: try SupervisorLog(directory: logsDirectory)),
            jobs: SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: jobsDirectory)),
            downloads: SupervisorBackupDownloadEndpoint(
                storage: try SupervisorBackupStorage(directory: backupsDirectory)
            ),
            apps: try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("apps"))
        )

        let response = await router.response(to: request("/store/repositories"))
        XCTAssertEqual(response.status, 200)
        let repositories = try XCTUnwrap(try data(response)["data"] as? [[String: Any]])
        XCTAssertEqual(repositories.first?["slug"] as? String, "core")
    }

    func testReadsYAMLAppConfiguration() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".yaml")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(
            """
            name: Example
            slug: example
            version: "1.2.3"
            arch:
              - aarch64
            image: ghcr.io/example/app
            """.utf8
        ).write(to: file)

        let config = try XCTUnwrap(SupervisorAppsEndpoint.readMapping(file))
        XCTAssertEqual(config["name"] as? String, "Example")
        XCTAssertEqual(config["slug"] as? String, "example")
        XCTAssertEqual(config["arch"] as? [String], ["aarch64"])
    }

    func testOfficialCatalogWithoutRepositoryManifestAndDifferentFolderNames() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        for (folder, slug) in [
            ("silabs-multiprotocol", "silabs_multiprotocol"),
            ("speech_to_phrase", "speech-to-phrase"),
        ] {
            let app = fixture.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try Data(
                """
                name: Example
                slug: \(slug)
                description: Example app
                version: "1.0"
                arch: [aarch64]
                image: ghcr.io/example/app
                """.utf8
            ).write(to: app.appendingPathComponent("config.yaml"))
        }
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("apps")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let store = await endpoint.response(to: request("/store"))
        XCTAssertEqual(store.status, 200)
        let outer = try data(store)
        let contents = try XCTUnwrap(outer["data"] as? [String: Any])
        let apps = try XCTUnwrap(contents["addons"] as? [[String: Any]])
        XCTAssertEqual(
            apps.compactMap { $0["slug"] as? String }.sorted(),
            ["core_silabs_multiprotocol", "core_speech-to-phrase"])

        let reload = await endpoint.response(to: request("/store/reload", method: "POST"))
        XCTAssertEqual(reload.status, 200)
        let detail = await endpoint.response(to: request("/store/addons/core_silabs_multiprotocol"))
        XCTAssertEqual(detail.status, 200)
        let definition = try await endpoint.definition(for: "core_silabs_multiprotocol")
        XCTAssertEqual(definition.image, "ghcr.io/example/app:1.0")
        var record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        let stoppedInfo = await endpoint.selfInfo(for: record)
        let stoppedDetails = try XCTUnwrap(try data(stoppedInfo)["data"] as? [String: Any])
        XCTAssertEqual(stoppedDetails["installed"] as? Bool, true)
        XCTAssertEqual(stoppedDetails["state"] as? String, "stopped")
        XCTAssertEqual(stoppedDetails["version"] as? String, "1.0")
        record.state = .running
        let ownInfo = await endpoint.selfInfo(for: record)
        let ownDetails = try XCTUnwrap(try data(ownInfo)["data"] as? [String: Any])
        XCTAssertEqual(ownDetails["installed"] as? Bool, true)
        XCTAssertEqual(ownDetails["state"] as? String, "started")
        XCTAssertEqual(ownDetails["version"] as? String, "1.0")
        XCTAssertEqual(ownDetails["boot"] as? String, "auto")
        XCTAssertEqual(ownDetails["ip_address"] as? String, "0.0.0.0")
    }

    func testCustomRepositoryStillRequiresMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = try SupervisorAppsEndpoint(directory: directory) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: destination),
                    withIntermediateDirectories: true)
            }
        }
        let response = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/apps"}"#
            ))
        XCTAssertEqual(response.status, 500)
    }

    func testUninstalledAppInfoAndAssetsUseLegacyRoutes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        let app = fixture.appendingPathComponent("example")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        try Data(
            """
            name: Example
            slug: example
            description: Example app
            version: "1.0"
            arch: [aarch64]
            options:
              enabled: true
            """.utf8
        ).write(to: app.appendingPathComponent("config.yaml"))
        let icon = Data([137, 80, 78, 71, 13, 10, 26, 10])
        let logo = Data([137, 80, 78, 71, 13, 10, 26, 10, 1])
        try icon.write(to: app.appendingPathComponent("icon.png"))
        try logo.write(to: app.appendingPathComponent("logo.png"))
        try Data("App documentation".utf8).write(to: app.appendingPathComponent("DOCS.md"))
        try Data("App changelog".utf8).write(to: app.appendingPathComponent("CHANGELOG.md"))
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("apps")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }

        let info = await endpoint.response(to: request("/addons/core_example/info", body: "{}"))
        XCTAssertEqual(info.status, 200)
        let outer = try data(info)
        let details = try XCTUnwrap(outer["data"] as? [String: Any])
        XCTAssertEqual(details["slug"] as? String, "core_example")
        XCTAssertEqual(details["state"] as? String, "unknown")
        XCTAssertTrue(details["version"] is NSNull)
        XCTAssertEqual((details["options"] as? [String: Bool])?["enabled"], true)
        XCTAssertEqual(details["changelog"] as? Bool, true)

        for (resource, expected, contentType) in [
            ("icon", icon, "image/png"), ("logo", logo, "image/png"),
            ("documentation", Data("App documentation".utf8), "text/plain"),
            ("changelog", Data("App changelog".utf8), "text/plain"),
        ] {
            let response = await endpoint.response(to: request("/addons/core_example/\(resource)"))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.contentType, contentType)
            guard case .data(let body) = response.body else { return XCTFail("Expected data") }
            XCTAssertEqual(body, expected)
        }
        let missing = await endpoint.response(to: request("/addons/core_missing/icon"))
        XCTAssertEqual(missing.status, 404)
        let install = await endpoint.response(to: request("/addons/core_example/install", method: "POST"))
        XCTAssertNotEqual(install.status, 200)
    }

    func testRepositorySlugHashingIsCaseInsensitiveAndAddReturnsEmptyData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        try Data("name: Zigbee2MQTT\nurl: https://github.com/Zigbee2MQTT/hassio-zigbee2mqtt\nmaintainer: Z2M\n".utf8)
            .write(to: fixture.appendingPathComponent("repository.yaml"))
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("apps")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let mixedCaseURL = "https://github.com/Zigbee2MQTT/hassio-zigbee2mqtt"
        let added = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"\#(mixedCaseURL)"}"#
            ))
        XCTAssertEqual(added.status, 200)
        let addedData = try XCTUnwrap(try data(added)["data"] as? [String: Any])
        XCTAssertTrue(addedData.isEmpty)

        // SHA1("https://github.com/zigbee2mqtt/hassio-zigbee2mqtt")[:8] == "45df7312"
        let listed = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(listed)["data"] as? [[String: Any]])
        let repo = try XCTUnwrap(repos.first { $0["source"] as? String == mixedCaseURL })
        XCTAssertEqual(repo["slug"] as? String, "45df7312")

        // Adding the same URL in lowercase must be rejected as duplicate.
        let duplicate = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"\#(mixedCaseURL.lowercased())"}"#
            ))
        XCTAssertEqual(duplicate.status, 400)
    }

    func testAppInfoAndSelfInfoIncludeIPAddressIngressWithoutDoubleSlashAndDetachedSupport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        let source = fixture.appendingPathComponent("editor")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        try Data("name: Custom\nurl: https://example.com/custom\nmaintainer: Example\n".utf8)
            .write(to: fixture.appendingPathComponent("repository.yaml"))
        try Data(
            """
            name: Editor
            slug: editor
            version: "1"
            arch: [aarch64]
            image: ghcr.io/example/app
            ingress: true
            ingress_entry: /ui
            ports:
              "8080/tcp": 8081
            """.utf8
        ).write(to: source.appendingPathComponent("config.yaml"))

        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        let ingress = SupervisorIngress { _ in nil }
        try await runtime.activate()
        await ingress.attach(runtime)
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs, ingress: ingress)

        let repoURL = "https://example.com/custom"
        let addRepo = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"\#(repoURL)"}"#
            ))
        XCTAssertEqual(addRepo.status, 200)
        let reposResponse = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(reposResponse)["data"] as? [[String: Any]])
        let repoSlug = try XCTUnwrap(repos.first { $0["source"] as? String == repoURL }?["slug"] as? String)
        let slug = "\(repoSlug)_editor"

        let install = await endpoint.response(to: request("/store/addons/\(slug)/install", method: "POST"))
        XCTAssertEqual(install.status, 200)

        // Stopped app reports 0.0.0.0
        let stoppedResponse = await endpoint.response(to: request("/addons/\(slug)/info"))
        let stoppedInfo = try XCTUnwrap(try data(stoppedResponse)["data"] as? [String: Any])
        XCTAssertEqual(stoppedInfo["ip_address"] as? String, "0.0.0.0")
        XCTAssertEqual(stoppedInfo["state"] as? String, "stopped")

        let start = await endpoint.response(to: request("/addons/\(slug)/start", method: "POST"))
        XCTAssertEqual(start.status, 200)

        // Running app reports actual IP and clean ingress_entry/ingress_url without double slash
        let runningResponse = await endpoint.response(to: request("/addons/\(slug)/info"))
        let runningInfo = try XCTUnwrap(try data(runningResponse)["data"] as? [String: Any])
        XCTAssertEqual(runningInfo["ip_address"] as? String, "192.0.2.1")
        let ingressEntry = try XCTUnwrap(runningInfo["ingress_entry"] as? String)
        let ingressURL = try XCTUnwrap(runningInfo["ingress_url"] as? String)
        XCTAssertTrue(ingressEntry.hasPrefix("/api/hassio_ingress/"))
        XCTAssertFalse(ingressEntry.hasSuffix("/"))
        XCTAssertEqual(ingressURL, "\(ingressEntry)/ui")
        XCTAssertFalse(ingressURL.contains("//"))
        XCTAssertEqual(runningInfo["ingress_port"] as? Int, 8099)

        // selfInfo returns complete installed details matching /addons/{slug}/info
        let fetchedRecord = try await registry.get(slug)
        let currentRecord = try XCTUnwrap(fetchedRecord)
        let ownInfoResponse = await endpoint.selfInfo(for: currentRecord)
        let ownInfo = try XCTUnwrap(try data(ownInfoResponse)["data"] as? [String: Any])
        XCTAssertEqual(ownInfo["ip_address"] as? String, "192.0.2.1")
        XCTAssertEqual(ownInfo["state"] as? String, "started")
        XCTAssertEqual(ownInfo["ingress_entry"] as? String, ingressEntry)
        XCTAssertEqual(ownInfo["ingress_url"] as? String, ingressURL)
        XCTAssertEqual(ownInfo["ingress_port"] as? Int, 8099)
        XCTAssertEqual(ownInfo["ingress_panel"] as? Bool, false)
        XCTAssertEqual((ownInfo["network"] as? [String: Int])?["8080/tcp"], 8081)
        XCTAssertEqual(ownInfo["boot"] as? String, "auto")
        XCTAssertEqual(ownInfo["boot_config"] as? String, "auto")
        XCTAssertEqual(ownInfo["protected"] as? Bool, true)
        XCTAssertEqual(ownInfo["startup"] as? String, "application")

        // Detached app (repository removed via reconcile) still returns 200 on info, selfInfo, changelog, documentation
        try await endpoint.reconcileRepositories([])
        let detachedResponse = await endpoint.response(to: request("/addons/\(slug)/info"))
        XCTAssertEqual(detachedResponse.status, 200)
        let detachedInfo = try XCTUnwrap(try data(detachedResponse)["data"] as? [String: Any])
        XCTAssertEqual(detachedInfo["detached"] as? Bool, true)
        XCTAssertEqual(detachedInfo["ip_address"] as? String, "192.0.2.1")
        XCTAssertEqual(detachedInfo["state"] as? String, "started")

        let detachedSelf = await endpoint.selfInfo(for: currentRecord)
        XCTAssertEqual(detachedSelf.status, 200)
        let detachedSelfData = try XCTUnwrap(try data(detachedSelf)["data"] as? [String: Any])
        XCTAssertEqual(detachedSelfData["detached"] as? Bool, true)

        for resource in ["changelog", "documentation"] {
            let res = await endpoint.response(to: request("/addons/\(slug)/\(resource)"))
            XCTAssertEqual(res.status, 200)
            XCTAssertEqual(res.contentType, "text/plain")
        }

        try await runtime.suspend()
    }

    func testOptionsSupportUnknownKeyStrippingNullResetAndMissingSchema() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        let withSchema = fixture.appendingPathComponent("with_schema")
        let noSchema = fixture.appendingPathComponent("no_schema")
        let falseSchema = fixture.appendingPathComponent("false_schema")
        for dir in [withSchema, noSchema, falseSchema] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        try Data(
            """
            name: With Schema
            slug: with_schema
            version: "1"
            arch: [aarch64]
            image: ghcr.io/example/app
            options:
              key: default_value
            schema:
              key: str?
            """.utf8
        ).write(to: withSchema.appendingPathComponent("config.yaml"))
        try Data(
            """
            name: No Schema
            slug: no_schema
            version: "1"
            arch: [aarch64]
            image: ghcr.io/example/app
            options:
              mode: auto
            """.utf8
        ).write(to: noSchema.appendingPathComponent("config.yaml"))
        try Data(
            """
            name: False Schema
            slug: false_schema
            version: "1"
            arch: [aarch64]
            image: ghcr.io/example/app
            schema: false
            """.utf8
        ).write(to: falseSchema.appendingPathComponent("config.yaml"))

        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        for slug in ["core_with_schema", "core_no_schema", "core_false_schema"] {
            let install = await endpoint.response(to: request("/store/addons/\(slug)/install", method: "POST"))
            XCTAssertEqual(install.status, 200, slug)
        }

        // Unknown keys are stripped on POST /options and accepted on /options/validate
        let validateUnknown = await endpoint.response(
            to: request(
                "/addons/core_with_schema/options/validate", method: "POST",
                body: #"{"key":"updated","extra":"ignored"}"#
            ))
        XCTAssertEqual(validateUnknown.status, 200)
        let validatedUnknownData = try XCTUnwrap(try data(validateUnknown)["data"] as? [String: Any])
        XCTAssertEqual(validatedUnknownData["valid"] as? Bool, true)
        XCTAssertEqual(validatedUnknownData["pwned"] as? Bool, false)

        let setWithUnknown = await endpoint.response(
            to: request(
                "/addons/core_with_schema/options", method: "POST",
                body: #"{"options":{"key":"updated","extra":"ignored"}}"#
            ))
        XCTAssertEqual(setWithUnknown.status, 200)
        let savedRecord = try await registry.get("core_with_schema")
        let savedWithSchema = try XCTUnwrap(savedRecord)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: savedWithSchema.options) as? [String: String],
            ["key": "updated"])

        // options: null resets to config.yaml defaults
        let reset = await endpoint.response(
            to: request(
                "/addons/core_with_schema/options", method: "POST", body: #"{"options":null}"#
            ))
        XCTAssertEqual(reset.status, 200)
        let resetRecord = try await registry.get("core_with_schema")
        let afterReset = try XCTUnwrap(resetRecord)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: afterReset.options) as? [String: String],
            ["key": "default_value"])

        // Apps without schema or with schema: false accept options and validate as valid
        for slug in ["core_no_schema", "core_false_schema"] {
            let setOpt = await endpoint.response(
                to: request(
                    "/addons/\(slug)/options", method: "POST", body: #"{"options":{"anything":123}}"#
                ))
            XCTAssertEqual(setOpt.status, 200, slug)
            let valOpt = await endpoint.response(
                to: request(
                    "/addons/\(slug)/options/validate", method: "POST", body: #"{"anything":123}"#
                ))
            XCTAssertEqual(valOpt.status, 200, slug)
            let valData = try XCTUnwrap(try data(valOpt)["data"] as? [String: Any])
            XCTAssertEqual(valData["valid"] as? Bool, true)
            XCTAssertEqual(valData["pwned"] as? Bool, false)
        }

        try await runtime.suspend()
    }

    func testRepositoryRemovalChecksInstalledAppsAndCatalogIsolatesInvalidApps() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        let validApp = fixture.appendingPathComponent("valid")
        let brokenApp = fixture.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: validApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: brokenApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git"),
            withIntermediateDirectories: true)
        try Data("name: Custom\nurl: https://example.com/custom\nmaintainer: Example\n".utf8)
            .write(to: fixture.appendingPathComponent("repository.yaml"))
        try Data(
            """
            name: Valid
            slug: valid
            version: "1"
            arch: [aarch64]
            image: ghcr.io/example/app
            """.utf8
        ).write(to: validApp.appendingPathComponent("config.yaml"))
        try Data(":::invalid yaml:::\n\t[unclosed".utf8)
            .write(to: brokenApp.appendingPathComponent("config.yaml"))

        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        let repoURL = "https://example.com/custom"
        let addRepo = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"\#(repoURL)"}"#
            ))
        XCTAssertEqual(addRepo.status, 200)
        let reposResponse = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(reposResponse)["data"] as? [[String: Any]])
        let repoSlug = try XCTUnwrap(repos.first { $0["source"] as? String == repoURL }?["slug"] as? String)

        // Broken app config does not fail the catalog; valid app is still listed
        let storeAddons = await endpoint.response(to: request("/store/addons"))
        XCTAssertEqual(storeAddons.status, 200)
        let addons = try XCTUnwrap((try data(storeAddons)["data"] as? [String: Any])?["addons"] as? [[String: Any]])
        XCTAssertTrue(addons.contains { $0["slug"] as? String == "\(repoSlug)_valid" })

        // Missing changelog & documentation on catalog app return 200 text/plain
        for resource in ["changelog", "documentation"] {
            let res = await endpoint.response(to: request("/addons/\(repoSlug)_valid/\(resource)"))
            XCTAssertEqual(res.status, 200)
            XCTAssertEqual(res.contentType, "text/plain")
        }

        // Install app from custom repo -> DELETE repository must be rejected with 400
        let installResponse = await endpoint.response(
            to: request(
                "/store/addons/\(repoSlug)_valid/install", method: "POST"
            ))
        XCTAssertEqual(installResponse.status, 200)
        let refused = await endpoint.response(to: request("/store/repositories/\(repoSlug)", method: "DELETE"))
        XCTAssertEqual(refused.status, 400)

        // Uninstall app -> DELETE repository now succeeds
        let uninstallResponse = await endpoint.response(
            to: request(
                "/addons/\(repoSlug)_valid/uninstall", method: "POST"
            ))
        XCTAssertEqual(uninstallResponse.status, 200)
        let removed = await endpoint.response(to: request("/store/repositories/\(repoSlug)", method: "DELETE"))
        XCTAssertEqual(removed.status, 200)

        try await runtime.suspend()
    }

    func testSecuritySysOptionsStatsRebuildAndBootLogs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalogDirectory = directory.appendingPathComponent("catalog")
        let appDirectory = catalogDirectory.appendingPathComponent("repositories/core/example", isDirectory: true)
        try FileManager.default.createDirectory(at: appDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: catalogDirectory.appendingPathComponent("repositories/core/.git", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data(
            """
            name: Example
            slug: example
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/app
            """.utf8
        ).write(to: appDirectory.appendingPathComponent("config.yaml"))

        let testBootID = "abcdef0123456789abcdef0123456789"
        let endpoint = try SupervisorAppsEndpoint(directory: catalogDirectory, bootID: testBootID) { _ in }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let liveStats = SupervisorAppStats(
            cpuPercent: 7.5, memoryUsage: 2048, memoryLimit: 8192, memoryPercent: 25.0,
            networkRx: 512, networkTx: 256, blkRead: 1024, blkWrite: 4096
        )
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData,
            launch: { _, _ in EndpointAppGuest(stats: liveStats) },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) },
            report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        // Stats for uninstalled app -> 404
        let missingStats = await endpoint.response(to: request("/addons/core_example/stats"))
        XCTAssertEqual(missingStats.status, 404)

        // Install app
        let installed = await endpoint.response(to: request("/addons/core_example/install", method: "POST"))
        XCTAssertEqual(installed.status, 200)

        // Stats when stopped -> zeros
        let stoppedStats = await endpoint.response(to: request("/addons/core_example/stats"))
        XCTAssertEqual(stoppedStats.status, 200)
        let stoppedData = try XCTUnwrap(try data(stoppedStats)["data"] as? [String: Any])
        XCTAssertEqual(stoppedData["memory_usage"] as? Int, 0)
        XCTAssertEqual(stoppedData["cpu_percent"] as? Double, 0.0)

        // Security endpoint
        let invalidSecurity = await endpoint.response(
            to: request(
                "/addons/core_example/security", method: "POST", body: #"{"protected":"yes"}"#
            ))
        XCTAssertEqual(invalidSecurity.status, 400)
        let setSecurity = await endpoint.response(
            to: request(
                "/addons/core_example/security", method: "POST", body: #"{"protected":false}"#
            ))
        XCTAssertEqual(setSecurity.status, 200)

        // Sys options endpoint
        let invalidSys = await endpoint.response(
            to: request(
                "/addons/core_example/sys_options", method: "POST",
                body: #"{"system_managed":false,"system_managed_config_entry":"entry-1"}"#
            ))
        XCTAssertEqual(invalidSys.status, 400)
        let setSys = await endpoint.response(
            to: request(
                "/addons/core_example/sys_options", method: "POST",
                body: #"{"system_managed":true,"system_managed_config_entry":"entry-1"}"#
            ))
        XCTAssertEqual(setSys.status, 200)

        // Verify reflected in /addons/{slug}/info
        let infoResponse = await endpoint.response(to: request("/addons/core_example/info"))
        XCTAssertEqual(infoResponse.status, 200)
        let infoData = try XCTUnwrap(try data(infoResponse)["data"] as? [String: Any])
        XCTAssertEqual(infoData["protected"] as? Bool, false)
        XCTAssertEqual(infoData["system_managed"] as? Bool, true)
        XCTAssertEqual(infoData["system_managed_config_entry"] as? String, "entry-1")

        // Start app -> stats reflect live guest metrics
        let started = await endpoint.response(to: request("/addons/core_example/start", method: "POST"))
        XCTAssertEqual(started.status, 200)
        let runningStats = await endpoint.response(to: request("/addons/core_example/stats"))
        XCTAssertEqual(runningStats.status, 200)
        let runningData = try XCTUnwrap(try data(runningStats)["data"] as? [String: Any])
        XCTAssertEqual(runningData["cpu_percent"] as? Double, 7.5)
        XCTAssertEqual(runningData["memory_usage"] as? Int, 2048)
        XCTAssertEqual(runningData["memory_limit"] as? Int, 8192)
        XCTAssertEqual(runningData["network_rx"] as? Int, 512)
        XCTAssertEqual(runningData["blk_write"] as? Int, 4096)

        // Rebuild app (foreground & background)
        let rebuildSync = await endpoint.response(
            to: request(
                "/addons/core_example/rebuild", method: "POST", body: #"{"force":true}"#
            ))
        XCTAssertEqual(rebuildSync.status, 200)
        let rebuildBg = await endpoint.response(
            to: request(
                "/addons/core_example/rebuild", method: "POST", body: #"{"background":true}"#
            ))
        XCTAssertEqual(rebuildBg.status, 200)
        let rebuildData = try XCTUnwrap(try data(rebuildBg)["data"] as? [String: Any])
        let jobID = try XCTUnwrap(rebuildData["job_id"] as? String)
        let jobEndpoint = SupervisorJobEndpoint(jobs: jobs)
        let jobResponse = await jobEndpoint.response(to: request("/jobs/\(jobID)"))
        XCTAssertEqual(jobResponse.status, 200)
        let jobPayload = try XCTUnwrap(try data(jobResponse)["data"] as? [String: Any])
        XCTAssertEqual(jobPayload["name"] as? String, "app_manager_rebuild")

        // Boot logs endpoints
        let logStore = try await logs.store(for: "core_example")
        try logStore.write(Data("hello from app\n".utf8))
        let boot0 = await endpoint.response(to: request("/addons/core_example/logs/boots/0"))
        XCTAssertEqual(boot0.status, 200)
        if case .data(let body) = boot0.body {
            XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("hello from app"))
        } else {
            XCTFail("Expected log data")
        }
        let bootIDLatest = await endpoint.response(to: request("/addons/core_example/logs/boots/\(testBootID)/latest"))
        XCTAssertEqual(bootIDLatest.status, 200)
        let invalidBoot = await endpoint.response(to: request("/addons/core_example/logs/boots/invalidboot"))
        XCTAssertEqual(invalidBoot.status, 400)

        try await runtime.suspend()
    }

    func testReloadRepairAndVersionedStoreInstallUpdate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture", isDirectory: true)
        let appDir = fixture.appendingPathComponent("example", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("name: Custom Repo\n".utf8).write(to: fixture.appendingPathComponent("repository.yaml"))
        let configURL = appDir.appendingPathComponent("config.yaml")
        try Data(
            """
            name: Example
            slug: example
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/app
            """.utf8
        ).write(to: configURL)

        let gitCalls = GitCallRecorder()
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            await gitCalls.record(arguments)
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        // Add custom repo
        let addRepo = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/repo"}"#
            ))
        XCTAssertEqual(addRepo.status, 200)
        let reposResponse = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(reposResponse)["data"] as? [[String: Any]])
        let repoSlug = try XCTUnwrap(
            repos.first { $0["source"] as? String == "https://example.com/repo" }?["slug"] as? String)

        // POST /addons/reload triggers git pull/clone
        let reload = await endpoint.response(to: request("/addons/reload", method: "POST"))
        XCTAssertEqual(reload.status, 200)
        let callsAfterReload = await gitCalls.all()
        XCTAssertTrue(callsAfterReload.contains { $0.contains("pull") })

        // POST /store/repositories/{repo}/repair re-clones
        let repairMissing = await endpoint.response(to: request("/store/repositories/deadbeef/repair", method: "POST"))
        XCTAssertEqual(repairMissing.status, 404)
        let repairInvalid = await endpoint.response(to: request("/store/repositories/not-valid/repair", method: "POST"))
        XCTAssertEqual(repairInvalid.status, 400)
        let cloneCountBefore = await gitCalls.all().filter { $0.first == "clone" }.count
        let repair = await endpoint.response(to: request("/store/repositories/\(repoSlug)/repair", method: "POST"))
        XCTAssertEqual(repair.status, 200)
        let cloneCountAfter = await gitCalls.all().filter { $0.first == "clone" }.count
        XCTAssertEqual(cloneCountAfter, cloneCountBefore + 1)

        // Versioned install: wrong version -> 404, right version -> 200
        let wrongInstall = await endpoint.response(
            to: request(
                "/store/addons/\(repoSlug)_example/install/9.9.9", method: "POST"
            ))
        XCTAssertEqual(wrongInstall.status, 404)
        let rightInstall = await endpoint.response(
            to: request(
                "/store/addons/\(repoSlug)_example/install/1.0.0", method: "POST"
            ))
        XCTAssertEqual(rightInstall.status, 200)

        // Bump version in cloned repo and test versioned update
        let installedConfig = directory.appendingPathComponent("catalog/repositories/\(repoSlug)/example/config.yaml")
        try Data(
            """
            name: Example
            slug: example
            version: "2.0.0"
            arch: [aarch64]
            image: ghcr.io/example/app
            """.utf8
        ).write(to: installedConfig)
        let wrongUpdate = await endpoint.response(
            to: request(
                "/store/addons/\(repoSlug)_example/update/1.5.0", method: "POST"
            ))
        XCTAssertEqual(wrongUpdate.status, 404)
        let rightUpdate = await endpoint.response(
            to: request(
                "/store/addons/\(repoSlug)_example/update/2.0.0", method: "POST"
            ))
        XCTAssertEqual(rightUpdate.status, 200)
        let updatedRecord = try await registry.get("\(repoSlug)_example")
        XCTAssertEqual(updatedRecord?.version, "2.0.0")

        try await runtime.suspend()
    }

    func testLifecycleOptionsAndAutoUpdateOnReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture", isDirectory: true)
        let autoAppDir = fixture.appendingPathComponent("autoapp", isDirectory: true)
        let manualAppDir = fixture.appendingPathComponent("manualapp", isDirectory: true)
        try FileManager.default.createDirectory(at: autoAppDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: manualAppDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("name: Custom Repo\n".utf8).write(to: fixture.appendingPathComponent("repository.yaml"))
        try Data(
            """
            name: Auto App
            slug: autoapp
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/autoapp
            boot: auto
            watchdog: http://[HOST]:[PORT:8099]/health
            """.utf8
        ).write(to: autoAppDir.appendingPathComponent("config.yaml"))
        try Data(
            """
            name: Manual Only App
            slug: manualapp
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/manualapp
            boot: manual_only
            """.utf8
        ).write(to: manualAppDir.appendingPathComponent("config.yaml"))

        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        let addRepo = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/lifecycle"}"#
            ))
        XCTAssertEqual(addRepo.status, 200)
        let reposResponse = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(reposResponse)["data"] as? [[String: Any]])
        let repoSlug = try XCTUnwrap(
            repos.first { $0["source"] as? String == "https://example.com/lifecycle" }?["slug"] as? String)
        let autoSlug = "\(repoSlug)_autoapp"
        let manualSlug = "\(repoSlug)_manualapp"

        let installAuto = await endpoint.response(to: request("/addons/\(autoSlug)/install", method: "POST"))
        XCTAssertEqual(installAuto.status, 200)
        let installManual = await endpoint.response(to: request("/addons/\(manualSlug)/install", method: "POST"))
        XCTAssertEqual(installManual.status, 200)

        // Configure boot, auto_update, watchdog via POST /addons/{slug}/options
        let setOpts = await endpoint.response(
            to: request(
                "/addons/\(autoSlug)/options", method: "POST",
                body: #"{"boot":"manual","auto_update":true,"watchdog":true}"#
            ))
        XCTAssertEqual(setOpts.status, 200)
        let autoInfoResponse = await endpoint.response(to: request("/addons/\(autoSlug)/info"))
        let autoInfo = try XCTUnwrap(try data(autoInfoResponse)["data"] as? [String: Any])
        XCTAssertEqual(autoInfo["boot"] as? String, "manual")
        XCTAssertEqual(autoInfo["boot_config"] as? String, "auto")
        XCTAssertEqual(autoInfo["auto_update"] as? Bool, true)
        XCTAssertEqual(autoInfo["watchdog"] as? Bool, true)

        // manual_only app rejects boot: "auto"
        let badBoot = await endpoint.response(
            to: request(
                "/addons/\(manualSlug)/options", method: "POST",
                body: #"{"boot":"auto"}"#
            ))
        XCTAssertEqual(badBoot.status, 400)

        // Bump both apps to 2.0.0 in the local repo and trigger POST /store/reload
        let repoRoot = directory.appendingPathComponent("catalog/repositories/\(repoSlug)")
        try Data(
            """
            name: Auto App
            slug: autoapp
            version: "2.0.0"
            arch: [aarch64]
            image: ghcr.io/example/autoapp
            boot: auto
            watchdog: http://[HOST]:[PORT:8099]/health
            """.utf8
        ).write(to: repoRoot.appendingPathComponent("autoapp/config.yaml"))
        try Data(
            """
            name: Manual Only App
            slug: manualapp
            version: "2.0.0"
            arch: [aarch64]
            image: ghcr.io/example/manualapp
            boot: manual_only
            """.utf8
        ).write(to: repoRoot.appendingPathComponent("manualapp/config.yaml"))

        let reload = await endpoint.response(to: request("/store/reload", method: "POST"))
        XCTAssertEqual(reload.status, 200)
        let updatedAuto = try await registry.get(autoSlug)
        let unchangedManual = try await registry.get(manualSlug)
        XCTAssertEqual(updatedAuto?.version, "2.0.0")
        XCTAssertEqual(updatedAuto?.autoUpdate, true)
        XCTAssertEqual(updatedAuto?.watchdog, true)
        XCTAssertEqual(unchangedManual?.version, "1.0.0")

        try await runtime.suspend()
    }

    func testNetworkPortRemappingAndUnmappingAndResetViaOptions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture", isDirectory: true)
        let appDir = fixture.appendingPathComponent("netapp", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("name: Custom Repo\n".utf8).write(to: fixture.appendingPathComponent("repository.yaml"))
        try Data(
            """
            name: Net App
            slug: netapp
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/netapp
            ports:
              "53/tcp": 5353
              "53/udp": 5353
              "8080/tcp": null
            """.utf8
        ).write(to: appDir.appendingPathComponent("config.yaml"))

        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        let addRepo = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/net"}"#
            ))
        XCTAssertEqual(addRepo.status, 200)
        let reposResponse = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(reposResponse)["data"] as? [[String: Any]])
        let repoSlug = try XCTUnwrap(
            repos.first { $0["source"] as? String == "https://example.com/net" }?["slug"] as? String)
        let slug = "\(repoSlug)_netapp"

        let install = await endpoint.response(to: request("/addons/\(slug)/install", method: "POST"))
        XCTAssertEqual(install.status, 200)

        let initialInfoResp = await endpoint.response(to: request("/addons/\(slug)/info"))
        let initialInfo = try XCTUnwrap(try data(initialInfoResp)["data"] as? [String: Any])
        let initialNetwork = try XCTUnwrap(initialInfo["network"] as? [String: Any])
        XCTAssertEqual(initialNetwork["53/tcp"] as? Int, 5353)
        XCTAssertEqual(initialNetwork["53/udp"] as? Int, 5353)
        XCTAssertTrue(initialNetwork["8080/tcp"] is NSNull)

        // Remap 8080/tcp -> 9090 and unmap 53/tcp -> null
        let remap = await endpoint.response(
            to: request(
                "/addons/\(slug)/options", method: "POST",
                body: #"{"network":{"8080/tcp":9090,"53/tcp":null}}"#
            ))
        XCTAssertEqual(remap.status, 200)
        let remappedInfoResp = await endpoint.response(to: request("/addons/\(slug)/info"))
        let remappedInfo = try XCTUnwrap(try data(remappedInfoResp)["data"] as? [String: Any])
        let remappedNetwork = try XCTUnwrap(remappedInfo["network"] as? [String: Any])
        XCTAssertTrue(remappedNetwork["53/tcp"] is NSNull)
        XCTAssertEqual(remappedNetwork["53/udp"] as? Int, 5353)
        XCTAssertEqual(remappedNetwork["8080/tcp"] as? Int, 9090)

        // Unknown port key rejected
        let unknownPort = await endpoint.response(
            to: request(
                "/addons/\(slug)/options", method: "POST",
                body: #"{"network":{"9999/tcp":9999}}"#
            ))
        XCTAssertEqual(unknownPort.status, 400)

        // Host port collision on same transport rejected
        let collision = await endpoint.response(
            to: request(
                "/addons/\(slug)/options", method: "POST",
                body: #"{"network":{"53/tcp":9090}}"#
            ))
        XCTAssertEqual(collision.status, 400)

        // Reset network to defaults via null
        let reset = await endpoint.response(
            to: request(
                "/addons/\(slug)/options", method: "POST",
                body: #"{"network":null}"#
            ))
        XCTAssertEqual(reset.status, 200)
        let resetInfoResp = await endpoint.response(to: request("/addons/\(slug)/info"))
        let resetInfo = try XCTUnwrap(try data(resetInfoResp)["data"] as? [String: Any])
        let resetNetwork = try XCTUnwrap(resetInfo["network"] as? [String: Any])
        XCTAssertEqual(resetNetwork["53/tcp"] as? Int, 5353)
        XCTAssertEqual(resetNetwork["53/udp"] as? Int, 5353)
        XCTAssertTrue(resetNetwork["8080/tcp"] is NSNull)

        try await runtime.suspend()
    }

    func testAudioInputAndOutputOptionsPersistClearAndValidate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture", isDirectory: true)
        let audioAppDir = fixture.appendingPathComponent("voiceapp", isDirectory: true)
        let plainAppDir = fixture.appendingPathComponent("plainapp", isDirectory: true)
        try FileManager.default.createDirectory(at: audioAppDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plainAppDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("name: Audio Repo\n".utf8).write(to: fixture.appendingPathComponent("repository.yaml"))
        try Data(
            """
            name: Voice App
            slug: voiceapp
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/voiceapp
            audio: true
            """.utf8
        ).write(to: audioAppDir.appendingPathComponent("config.yaml"))
        try Data(
            """
            name: Plain App
            slug: plainapp
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/plainapp
            """.utf8
        ).write(to: plainAppDir.appendingPathComponent("config.yaml"))

        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        let addRepo = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/audio"}"#
            ))
        XCTAssertEqual(addRepo.status, 200)
        let reposResponse = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(reposResponse)["data"] as? [[String: Any]])
        let repoSlug = try XCTUnwrap(
            repos.first { $0["source"] as? String == "https://example.com/audio" }?["slug"] as? String)
        let voiceSlug = "\(repoSlug)_voiceapp"
        let plainSlug = "\(repoSlug)_plainapp"

        let installVoice = await endpoint.response(to: request("/addons/\(voiceSlug)/install", method: "POST"))
        let installPlain = await endpoint.response(to: request("/addons/\(plainSlug)/install", method: "POST"))
        XCTAssertEqual(installVoice.status, 200)
        XCTAssertEqual(installPlain.status, 200)

        // Set audio_input and audio_output on audio-capable app
        let setAudio = await endpoint.response(
            to: request(
                "/addons/\(voiceSlug)/options", method: "POST",
                body:
                    #"{"audio_input":"macha_input.BuiltInMicrophoneDevice","audio_output":"macha_output.BuiltInSpeakerDevice"}"#
            ))
        XCTAssertEqual(setAudio.status, 200)
        let voiceInfoResp = await endpoint.response(to: request("/addons/\(voiceSlug)/info"))
        let voiceInfo = try XCTUnwrap(try data(voiceInfoResp)["data"] as? [String: Any])
        XCTAssertEqual(voiceInfo["audio"] as? Bool, true)
        XCTAssertEqual(voiceInfo["audio_input"] as? String, "macha_input.BuiltInMicrophoneDevice")
        XCTAssertEqual(voiceInfo["audio_output"] as? String, "macha_output.BuiltInSpeakerDevice")

        // Clear audio_input via null while preserving audio_output
        let clearInput = await endpoint.response(
            to: request(
                "/addons/\(voiceSlug)/options", method: "POST",
                body: #"{"audio_input":null}"#
            ))
        XCTAssertEqual(clearInput.status, 200)
        let clearedInfoResp = await endpoint.response(to: request("/addons/\(voiceSlug)/info"))
        let clearedInfo = try XCTUnwrap(try data(clearedInfoResp)["data"] as? [String: Any])
        XCTAssertTrue(clearedInfo["audio_input"] is NSNull)
        XCTAssertEqual(clearedInfo["audio_output"] as? String, "macha_output.BuiltInSpeakerDevice")

        // Reject invalid audio profile and non-audio app
        let invalidProfile = await endpoint.response(
            to: request(
                "/addons/\(voiceSlug)/options", method: "POST",
                body: #"{"audio_output":"invalid space"}"#
            ))
        XCTAssertEqual(invalidProfile.status, 400)

        let unsupportedApp = await endpoint.response(
            to: request(
                "/addons/\(plainSlug)/options", method: "POST",
                body: #"{"audio_output":"macha_output.BuiltInSpeakerDevice"}"#
            ))
        XCTAssertEqual(unsupportedApp.status, 400)

        try await runtime.suspend()
    }

    func testOptionsSecretsPwnedValidationAndTranslations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let sharedDir = directory.appendingPathComponent("shared", isDirectory: true)
        let configDir = sharedDir.appendingPathComponent("config", isDirectory: true)
        let sslDir = sharedDir.appendingPathComponent("ssl", isDirectory: true)
        try FileManager.default.createDirectory(
            at: configDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: sslDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sharedDir.path)
        try Data("mqtt_pass: breached-pass\nclean_pass: super-unique-pass\n".utf8)
            .write(to: configDir.appendingPathComponent("secrets.yaml"))

        let fixture = directory.appendingPathComponent("fixture-options")
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent("optapp/translations"),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data("name: Options Repo\n".utf8).write(to: fixture.appendingPathComponent("repository.yaml"))
        try Data(
            """
            name: Options App
            version: "1.0.0"
            slug: optapp
            description: Options test app
            arch:
              - aarch64
            image: ghcr.io/example/optapp
            options:
              device_path: /dev/ttyUSB0
              password: initial
            schema:
              device_path: device(subsystem=tty)
              password: password
            """.utf8
        ).write(to: fixture.appendingPathComponent("optapp/config.yaml"))
        try Data(
            """
            configuration:
              device_path:
                name: Serial Device
              password:
                name: Password
            """.utf8
        ).write(to: fixture.appendingPathComponent("optapp/translations/en.yaml"))
        try Data(#"{"configuration":{"password":{"name":"Passwort"}}}"#.utf8)
            .write(to: fixture.appendingPathComponent("optapp/translations/de.json"))

        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("apps")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        let security = SupervisorSecurityEndpoint(directory: sharedDir)
        let breachedHash = SupervisorPwnedCheck.sha1Hex("breached-pass")
        let breachedPrefix = String(breachedHash.prefix(5))
        let breachedSuffix = String(breachedHash.dropFirst(5))
        await endpoint.attach(
            runtime: runtime, jobs: appJobs, logs: logs,
            sharedDirectory: sharedDir,
            isPwnedEnabled: { await security.isPwnedEnabled() },
            pwnedLookup: { prefix in
                prefix == breachedPrefix ? "\(breachedSuffix):99\r\n" : ""
            }
        )

        let addRepo = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/opt"}"#
            ))
        XCTAssertEqual(addRepo.status, 200)
        let reposResponse = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(reposResponse)["data"] as? [[String: Any]])
        let repoSlug = try XCTUnwrap(
            repos.first { $0["source"] as? String == "https://example.com/opt" }?["slug"] as? String)
        let slug = "\(repoSlug)_optapp"

        // Uninstalled info exposes translations
        let uninstalledResp = await endpoint.response(to: request("/addons/\(slug)/info"))
        let uninstalled = try XCTUnwrap(try data(uninstalledResp)["data"] as? [String: Any])
        let uninstalledTranslations = try XCTUnwrap(uninstalled["translations"] as? [String: Any])
        XCTAssertNotNil(uninstalledTranslations["en"])
        XCTAssertNotNil(uninstalledTranslations["de"])

        let install = await endpoint.response(to: request("/addons/\(slug)/install", method: "POST"))
        XCTAssertEqual(install.status, 200)

        // Installed info exposes translations and device schema
        let infoResp = await endpoint.response(to: request("/addons/\(slug)/info"))
        let info = try XCTUnwrap(try data(infoResp)["data"] as? [String: Any])
        let translations = try XCTUnwrap(info["translations"] as? [String: Any])
        let enConfig = try XCTUnwrap((translations["en"] as? [String: Any])?["configuration"] as? [String: Any])
        XCTAssertEqual((enConfig["device_path"] as? [String: Any])?["name"] as? String, "Serial Device")

        // Save !secret option; /info preserves !secret, selfOptions resolves it
        let saveSecret = await endpoint.response(
            to: request(
                "/addons/\(slug)/options", method: "POST",
                body: #"{"options":{"device_path":"/dev/ttyACM0","password":"!secret mqtt_pass"}}"#
            ))
        XCTAssertEqual(saveSecret.status, 200)

        let afterSaveResp = await endpoint.response(to: request("/addons/\(slug)/info"))
        let afterSave = try XCTUnwrap(try data(afterSaveResp)["data"] as? [String: Any])
        let savedOptions = try XCTUnwrap(afterSave["options"] as? [String: Any])
        XCTAssertEqual(savedOptions["password"] as? String, "!secret mqtt_pass")

        let currentRecord = try await registry.get(slug)
        let unwrappedRecord = try XCTUnwrap(currentRecord)
        let selfOptResp = await endpoint.selfOptions(for: unwrappedRecord)
        let selfOptData = try XCTUnwrap(try data(selfOptResp)["data"] as? [String: Any])
        XCTAssertEqual(selfOptData["password"] as? String, "breached-pass")

        // Validate saved options detects pwned secret via HIBP
        let pwnedResp = await endpoint.response(to: request("/addons/\(slug)/options/validate", method: "POST"))
        let pwnedData = try XCTUnwrap(try data(pwnedResp)["data"] as? [String: Any])
        XCTAssertEqual(pwnedData["valid"] as? Bool, true)
        XCTAssertEqual(pwnedData["pwned"] as? Bool, true)

        // Clean secret reports pwned: false
        let cleanResp = await endpoint.response(
            to: request(
                "/addons/\(slug)/options/validate", method: "POST",
                body: #"{"device_path":"/dev/ttyACM0","password":"!secret clean_pass"}"#
            ))
        let cleanData = try XCTUnwrap(try data(cleanResp)["data"] as? [String: Any])
        XCTAssertEqual(cleanData["valid"] as? Bool, true)
        XCTAssertEqual(cleanData["pwned"] as? Bool, false)

        // Missing secret reports valid: false
        let missingResp = await endpoint.response(
            to: request(
                "/addons/\(slug)/options/validate", method: "POST",
                body: #"{"device_path":"/dev/ttyACM0","password":"!secret does_not_exist"}"#
            ))
        let missingData = try XCTUnwrap(try data(missingResp)["data"] as? [String: Any])
        XCTAssertEqual(missingData["valid"] as? Bool, false)

        // Disabling pwned in security endpoint skips pwned detection
        let disablePwned = await security.response(
            to: request(
                "/security/options", method: "POST", body: #"{"pwned":false}"#
            ))
        XCTAssertEqual(disablePwned.status, 200)
        let disabledResp = await endpoint.response(to: request("/addons/\(slug)/options/validate", method: "POST"))
        let disabledData = try XCTUnwrap(try data(disabledResp)["data"] as? [String: Any])
        XCTAssertEqual(disabledData["valid"] as? Bool, true)
        XCTAssertEqual(disabledData["pwned"] as? Bool, false)

        try await runtime.suspend()
    }

    func testContainerCapabilitiesInfoAndStdinEndpoint() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture", isDirectory: true)
        let stdinAppDir = fixture.appendingPathComponent("stdinapp", isDirectory: true)
        let plainAppDir = fixture.appendingPathComponent("plainapp", isDirectory: true)
        try FileManager.default.createDirectory(at: stdinAppDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plainAppDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("name: Custom Repo\n".utf8).write(to: fixture.appendingPathComponent("repository.yaml"))
        try Data(
            """
            name: Stdin App
            slug: stdinapp
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/stdinapp
            stdin: true
            tmpfs: true
            journald: true
            ulimits:
              nofile: 4096
            """.utf8
        ).write(to: stdinAppDir.appendingPathComponent("config.yaml"))
        try Data(
            """
            name: Plain App
            slug: plainapp
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/plainapp
            """.utf8
        ).write(to: plainAppDir.appendingPathComponent("config.yaml"))

        let guest = EndpointAppGuest()
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in guest },
            resolve: { _ in "sha256:" + String(repeating: "d", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        let addRepo = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/caps-repo"}"#
            ))
        XCTAssertEqual(addRepo.status, 200)
        let reposResp = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(reposResp)["data"] as? [[String: Any]])
        let repoSlug = try XCTUnwrap(
            repos.first { $0["source"] as? String == "https://example.com/caps-repo" }?["slug"] as? String)
        let stdinSlug = "\(repoSlug)_stdinapp"
        let plainSlug = "\(repoSlug)_plainapp"

        let installStdin = await endpoint.response(to: request("/addons/\(stdinSlug)/install", method: "POST"))
        XCTAssertEqual(installStdin.status, 200)
        let installPlain = await endpoint.response(to: request("/addons/\(plainSlug)/install", method: "POST"))
        XCTAssertEqual(installPlain.status, 200)

        // Info exposes stdin, tmpfs, journald
        let infoResp = await endpoint.response(to: request("/addons/\(stdinSlug)/info"))
        let info = try XCTUnwrap(try data(infoResp)["data"] as? [String: Any])
        XCTAssertEqual(info["stdin"] as? Bool, true)
        XCTAssertEqual(info["tmpfs"] as? Bool, true)
        XCTAssertEqual(info["journald"] as? Bool, true)

        // Stdin to missing app -> 404
        let missingResp = await endpoint.response(
            to: request("/addons/does_not_exist/stdin", method: "POST", body: "hi"))
        XCTAssertEqual(missingResp.status, 404)

        // Stdin to app without stdin enabled -> 400
        let disabledResp = await endpoint.response(
            to: request("/addons/\(plainSlug)/stdin", method: "POST", body: "hi"))
        XCTAssertEqual(disabledResp.status, 400)

        // Stdin to stopped app -> 409
        let stoppedResp = await endpoint.response(to: request("/addons/\(stdinSlug)/stdin", method: "POST", body: "hi"))
        XCTAssertEqual(stoppedResp.status, 409)

        // Start app and send stdin
        let started = await endpoint.response(to: request("/addons/\(stdinSlug)/start", method: "POST"))
        XCTAssertEqual(started.status, 200)
        let writeResp = await endpoint.response(
            to: request(
                "/addons/\(stdinSlug)/stdin", method: "POST", body: #"{"command":"ping"}"#
            ))
        XCTAssertEqual(writeResp.status, 200)
        let writes = await guest.stdinWrites
        XCTAssertEqual(writes, [Data("{\"command\":\"ping\"}\n".utf8)])

        try await runtime.suspend()
    }

    func testSourceBuiltAppInstallAndRebuildPassesBuildSpecToResolver() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture", isDirectory: true)
        let appDir = fixture.appendingPathComponent("localbuild", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: fixture.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("name: Custom Repo\n".utf8).write(to: fixture.appendingPathComponent("repository.yaml"))
        try Data(
            """
            name: Local Build App
            slug: localbuild
            version: "1.0.0"
            arch: [aarch64]
            """.utf8
        ).write(to: appDir.appendingPathComponent("config.yaml"))
        try Data("FROM alpine:3.20\n".utf8).write(to: appDir.appendingPathComponent("Dockerfile"))
        try Data(
            """
            build_from:
              aarch64: alpine:3.20
            """.utf8
        ).write(to: appDir.appendingPathComponent("build.yaml"))

        actor ResolveRecorder {
            private(set) var specs: [(image: String, buildFrom: String?, forceRebuild: Bool)] = []
            func record(_ def: SupervisorAppDefinition) -> String {
                specs.append((def.image, def.build?.buildFrom, def.build?.forceRebuild ?? false))
                return "sha256:" + String(repeating: specs.count == 1 ? "e" : "f", count: 64)
            }
        }
        let recorder = ResolveRecorder()
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { definition in await recorder.record(definition) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        let addRepo = await endpoint.response(
            to: request(
                "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/build-repo"}"#
            ))
        XCTAssertEqual(addRepo.status, 200)
        let reposResp = await endpoint.response(to: request("/store/repositories"))
        let repos = try XCTUnwrap(try data(reposResp)["data"] as? [[String: Any]])
        let repoSlug = try XCTUnwrap(
            repos.first { $0["source"] as? String == "https://example.com/build-repo" }?["slug"] as? String)
        let slug = "\(repoSlug)_localbuild"

        let installed = await endpoint.response(to: request("/addons/\(slug)/install", method: "POST"))
        XCTAssertEqual(installed.status, 200)
        let rebuilt = await endpoint.response(to: request("/addons/\(slug)/rebuild", method: "POST"))
        XCTAssertEqual(rebuilt.status, 200)

        let specs = await recorder.specs
        XCTAssertEqual(specs.count, 2)
        XCTAssertEqual(specs[0].image, "local/\(slug):1.0.0")
        XCTAssertEqual(specs[0].buildFrom, "alpine:3.20")
        XCTAssertEqual(specs[0].forceRebuild, false)
        XCTAssertEqual(specs[1].forceRebuild, true)

        try await runtime.suspend()
    }

    func testSecurityRatingCalculation() {
        // File editor: ingress enabled, default role, no host namespaces or privileges -> 5 + 2 = 7
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(ingress: true), 7)

        // No ingress, no host_network, no exposed ports -> 5 + 2 = 7
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(), 7)

        // Exposed ports without ingress or auth_api -> 5; with auth_api -> 6
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true), 5)
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, authAPI: true), 6)

        // AppArmor adjustments and upper clamp to 8
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(apparmor: "disable", ingress: true), 6)
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(apparmor: "profile", ingress: true), 8)
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(apparmor: "profile", ingress: true, signed: true), 8)

        // Signed bonus
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, signed: true), 6)

        // Sensitive capabilities and kernel_modules (only -1 once)
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, privileged: ["NET_ADMIN"]), 4)
        XCTAssertEqual(
            SupervisorAppsEndpoint.securityRating(
                hasExposedPorts: true, privileged: ["NET_ADMIN", "SYS_RAWIO"], kernelModules: true), 4)
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, kernelModules: true), 4)
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, privileged: ["CHOWN"]), 5)

        // Supervisor API role penalties
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, hassioRole: "manager"), 4)
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, hassioRole: "admin"), 3)

        // Host namespaces
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hostNetwork: true), 4)
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, hostPID: true), 3)
        XCTAssertEqual(SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, hostUTS: true), 5)
        XCTAssertEqual(
            SupervisorAppsEndpoint.securityRating(hasExposedPorts: true, privileged: ["SYS_ADMIN"], hostUTS: true), 3)

        // Docker API / full access override to 1, and lower clamp to 1
        XCTAssertEqual(
            SupervisorAppsEndpoint.securityRating(apparmor: "profile", ingress: true, signed: true, dockerAPI: true), 1)
        XCTAssertEqual(
            SupervisorAppsEndpoint.securityRating(apparmor: "profile", ingress: true, signed: true, fullAccess: true), 1
        )
        XCTAssertEqual(
            SupervisorAppsEndpoint.securityRating(
                apparmor: "disable", hostNetwork: true, privileged: ["SYS_ADMIN"],
                kernelModules: true, hassioRole: "admin", hostPID: true, hostUTS: true
            ),
            1
        )
    }

    func testSecurityRatingsInStoreInstalledAndDetachedPayloads() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalogDirectory = directory.appendingPathComponent("catalog")
        let repoRoot = catalogDirectory.appendingPathComponent("repositories/core", isDirectory: true)
        try FileManager.default.createDirectory(
            at: repoRoot.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true)

        // 1. File editor: ingress: true -> 7
        let editorDir = repoRoot.appendingPathComponent("configurator", isDirectory: true)
        try FileManager.default.createDirectory(at: editorDir, withIntermediateDirectories: true)
        try Data(
            """
            name: File editor
            slug: configurator
            version: "5.8.0"
            arch: [aarch64]
            image: ghcr.io/home-assistant/aarch64-addon-configurator
            ingress: true
            """.utf8
        ).write(to: editorDir.appendingPathComponent("config.yaml"))

        // 2. App with custom apparmor.txt and only null ports -> 5 + 1 + 2 = 8
        let profileDir = repoRoot.appendingPathComponent("profiled", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        try Data(
            """
            name: Profiled App
            slug: profiled
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/profiled
            ports:
              8080/tcp: null
            """.utf8
        ).write(to: profileDir.appendingPathComponent("config.yaml"))
        try Data("#include <tunables/global>\n".utf8).write(to: profileDir.appendingPathComponent("apparmor.txt"))

        // 3. App with apparmor: false, exposed port, manager role -> 5 - 1 - 1 = 3
        let lowDir = repoRoot.appendingPathComponent("exposed", isDirectory: true)
        try FileManager.default.createDirectory(at: lowDir, withIntermediateDirectories: true)
        try Data(
            """
            name: Exposed App
            slug: exposed
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/exposed
            apparmor: false
            hassio_role: manager
            ports:
              8080/tcp: 8080
            """.utf8
        ).write(to: lowDir.appendingPathComponent("config.yaml"))

        // 4. App with docker_api: true -> 1
        let dockerDir = repoRoot.appendingPathComponent("dockerapp", isDirectory: true)
        try FileManager.default.createDirectory(at: dockerDir, withIntermediateDirectories: true)
        try Data(
            """
            name: Docker App
            slug: dockerapp
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/dockerapp
            ingress: true
            docker_api: true
            """.utf8
        ).write(to: dockerDir.appendingPathComponent("config.yaml"))

        let endpoint = try SupervisorAppsEndpoint(directory: catalogDirectory) { _ in }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "b", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        // Store payloads
        let editorStoreResp = await endpoint.response(to: request("/store/addons/core_configurator"))
        let editorStore = try XCTUnwrap(try data(editorStoreResp)["data"] as? [String: Any])
        XCTAssertEqual(editorStore["rating"] as? Int, 7)
        XCTAssertEqual(editorStore["apparmor"] as? String, "default")

        let profileStoreResp = await endpoint.response(to: request("/store/addons/core_profiled"))
        let profileStore = try XCTUnwrap(try data(profileStoreResp)["data"] as? [String: Any])
        XCTAssertEqual(profileStore["rating"] as? Int, 8)
        XCTAssertEqual(profileStore["apparmor"] as? String, "profile")

        let exposedStoreResp = await endpoint.response(to: request("/store/addons/core_exposed"))
        let exposedStore = try XCTUnwrap(try data(exposedStoreResp)["data"] as? [String: Any])
        XCTAssertEqual(exposedStore["rating"] as? Int, 3)
        XCTAssertEqual(exposedStore["apparmor"] as? String, "disable")

        let dockerStoreResp = await endpoint.response(to: request("/store/addons/core_dockerapp"))
        let dockerStore = try XCTUnwrap(try data(dockerStoreResp)["data"] as? [String: Any])
        XCTAssertEqual(dockerStore["rating"] as? Int, 1)

        // Install File editor and verify installed info rating
        let installed = await endpoint.response(to: request("/store/addons/core_configurator/install", method: "POST"))
        XCTAssertEqual(installed.status, 200)
        let installedInfoResp = await endpoint.response(to: request("/addons/core_configurator/info"))
        let installedInfo = try XCTUnwrap(try data(installedInfoResp)["data"] as? [String: Any])
        XCTAssertEqual(installedInfo["rating"] as? Int, 7)

        // Remove catalog entry so app becomes detached; rating should still compute from record (ingress -> 7)
        try FileManager.default.removeItem(at: editorDir)
        let detachedInfoResp = await endpoint.response(to: request("/addons/core_configurator/info"))
        let detachedInfo = try XCTUnwrap(try data(detachedInfoResp)["data"] as? [String: Any])
        XCTAssertEqual(detachedInfo["detached"] as? Bool, true)
        XCTAssertEqual(detachedInfo["rating"] as? Int, 7)

        // Install exposed app, detach it; record has exposed port + manager role (default apparmor) -> 5 - 1 = 4
        let installedExposed = await endpoint.response(
            to: request("/store/addons/core_exposed/install", method: "POST"))
        XCTAssertEqual(installedExposed.status, 200)
        try FileManager.default.removeItem(at: lowDir)
        let detachedExposedResp = await endpoint.response(to: request("/addons/core_exposed/info"))
        let detachedExposed = try XCTUnwrap(try data(detachedExposedResp)["data"] as? [String: Any])
        XCTAssertEqual(detachedExposed["detached"] as? Bool, true)
        XCTAssertEqual(detachedExposed["rating"] as? Int, 4)

        try await runtime.suspend()
    }

    func testMachineCompatibilityInStoreAvailabilityAndInstall() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalogDirectory = directory.appendingPathComponent("catalog")
        let repoRoot = catalogDirectory.appendingPathComponent("repositories/core", isDirectory: true)
        try FileManager.default.createDirectory(
            at: repoRoot.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true)

        let excludedDir = repoRoot.appendingPathComponent("excluded", isDirectory: true)
        try FileManager.default.createDirectory(at: excludedDir, withIntermediateDirectories: true)
        try Data(
            """
            name: Exclusion Only App
            slug: excluded
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/excluded
            machine:
              - "!raspberrypi3"
              - "!armv7"
            """.utf8
        ).write(to: excludedDir.appendingPathComponent("config.yaml"))

        let rpiDir = repoRoot.appendingPathComponent("rpionly", isDirectory: true)
        try FileManager.default.createDirectory(at: rpiDir, withIntermediateDirectories: true)
        try Data(
            """
            name: Raspberry Pi App
            slug: rpionly
            version: "1.0.0"
            arch: [aarch64]
            image: ghcr.io/example/rpionly
            machine:
              - raspberrypi4-64
            """.utf8
        ).write(to: rpiDir.appendingPathComponent("config.yaml"))

        let endpoint = try SupervisorAppsEndpoint(directory: catalogDirectory) { _ in }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "c", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs)

        let excludedStoreResp = await endpoint.response(to: request("/store/addons/core_excluded"))
        let excludedStore = try XCTUnwrap(try data(excludedStoreResp)["data"] as? [String: Any])
        XCTAssertEqual(excludedStore["available"] as? Bool, true)

        let excludedAvailability = await endpoint.response(to: request("/store/addons/core_excluded/availability"))
        XCTAssertEqual(excludedAvailability.status, 200)

        let rpiStoreResp = await endpoint.response(to: request("/store/addons/core_rpionly"))
        let rpiStore = try XCTUnwrap(try data(rpiStoreResp)["data"] as? [String: Any])
        XCTAssertEqual(rpiStore["available"] as? Bool, false)

        let rpiAvailability = await endpoint.response(to: request("/store/addons/core_rpionly/availability"))
        XCTAssertEqual(rpiAvailability.status, 409)
        XCTAssertEqual(try data(rpiAvailability)["message"] as? String, "App is not available for this machine")

        let rpiInfoResp = await endpoint.response(to: request("/addons/core_rpionly/info"))
        let rpiInfo = try XCTUnwrap(try data(rpiInfoResp)["data"] as? [String: Any])
        XCTAssertEqual(rpiInfo["machine"] as? [String], ["raspberrypi4-64"])
        XCTAssertEqual(rpiInfo["available"] as? Bool, false)

        let rpiInstall = await endpoint.response(to: request("/store/addons/core_rpionly/install", method: "POST"))
        XCTAssertEqual(rpiInstall.status, 400)

        let excludedInstall = await endpoint.response(
            to: request("/store/addons/core_excluded/install", method: "POST"))
        XCTAssertEqual(excludedInstall.status, 200)

        try await runtime.suspend()
    }

    private func makeEndpoint() throws -> SupervisorAppsEndpoint {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try SupervisorAppsEndpoint(directory: directory)
    }

    private func request(_ path: String, method: String = "GET", body: String = "") -> SupervisorHTTPRequest {
        SupervisorHTTPRequest(method: method, target: path, range: nil, body: Data(body.utf8))
    }

    private func data(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let body) = response.body,
            let value = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}
