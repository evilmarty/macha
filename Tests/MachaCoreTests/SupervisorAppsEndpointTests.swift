import Foundation
import XCTest
@testable import MachaCore

private actor EndpointAppGuest: SupervisorAppGuest {
    private var continuation: CheckedContinuation<Int32, any Error>?
    private var finished = false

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
}

private actor PanelNotifications {
    private var values: [String] = []
    private var failNext = false
    func failOnce() { failNext = true }
    func add(_ slug: String, _ enabled: Bool) throws {
        if failNext { failNext = false; throw SupervisorPanelNotificationError() }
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
        try FileManager.default.createDirectory(at: fixture.appendingPathComponent(".git"),
                                                withIntermediateDirectories: true)
        try Data("""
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
        """.utf8).write(to: source.appendingPathComponent("config.yaml"))
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(at: jobsDirectory, withIntermediateDirectories: true,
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
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs, ingress: ingress,
                              notifyPanel: { slug, enabled in try await notifications.add(slug, enabled) })
        let install = await endpoint.response(to: request("/store/addons/core_editor/install", method: "POST"))
        XCTAssertEqual(install.status, 200)
        await notifications.failOnce()
        let failedPush = await endpoint.response(to: request(
            "/addons/core_editor/options", method: "POST",
            body: #"{"ingress_panel":true,"options":{"key":"value"}}"#
        ))
        XCTAssertEqual(failedPush.status, 502)
        let afterFailure = try await registry.get("core_editor")
        XCTAssertEqual(afterFailure?.ingress?.panel, true)
        let enable = await endpoint.response(to: request(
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
        XCTAssertEqual(try PropertyListDecoder().decode(SupervisorAppRecord.self,
                                                        from: PropertyListEncoder().encode(XCTUnwrap(saved))),
                       saved)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(saved?.options)) as? [String: String],
                       ["key": "value"])
        let invalid = await endpoint.response(to: request(
            "/addons/core_editor/options", method: "POST", body: #"{"ingress_panel":"true"}"#
        ))
        XCTAssertEqual(invalid.status, 400)
        try Data("""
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
        """.utf8).write(to: directory.appendingPathComponent("catalog/repositories/core/editor/config.yaml"))
        let update = await endpoint.response(to: request("/store/addons/core_editor/update", method: "POST"))
        XCTAssertEqual(update.status, 200)
        let updated = try await registry.get("core_editor")
        XCTAssertEqual(updated?.ingress?.panel, true)
        XCTAssertEqual(updated?.ingress?.title, "Updated editor")
        XCTAssertEqual(updated?.ingress?.icon, "mdi:pencil")
        XCTAssertEqual(updated?.options, saved?.options)
        let disable = await endpoint.response(to: request(
            "/addons/core_editor/options", method: "POST", body: #"{"ingress_panel":false}"#
        ))
        XCTAssertEqual(disable.status, 200)
        let disabled = try await registry.get("core_editor")
        XCTAssertEqual(disabled?.ingress?.panel, false)
        XCTAssertEqual(disabled?.options, saved?.options)
        let enableAgain = await endpoint.response(to: request(
            "/addons/core_editor/options", method: "POST", body: #"{"ingress_panel":true}"#
        ))
        XCTAssertEqual(enableAgain.status, 200)
        let uninstall = await endpoint.response(to: request("/addons/core_editor/uninstall", method: "POST"))
        XCTAssertEqual(uninstall.status, 200)
        let sent = await notifications.all()
        XCTAssertEqual(sent, ["core_editor:true", "core_editor:false", "core_editor:true",
                              "core_editor:false", "core_editor:true", "core_editor:false"])
        try await runtime.suspend()
    }

    func testInstalledAppLifecycleAndLogsThroughSupervisorAPI() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        let source = fixture.appendingPathComponent("example")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fixture.appendingPathComponent(".git"),
                                                withIntermediateDirectories: true)
        try Data("""
        name: Example
        slug: example
        version: "1"
        arch: [aarch64]
        image: ghcr.io/example/app
        schema:
          key: str?
        """.utf8).write(to: source.appendingPathComponent("config.yaml"))
        let unsupported = fixture.appendingPathComponent("unsupported")
        try FileManager.default.createDirectory(at: unsupported, withIntermediateDirectories: false)
        try Data("""
        name: Unsupported
        slug: unsupported
        version: "1"
        arch: [aarch64]
        image: ghcr.io/example/app
        hassio_role: sensitive-example
        """.utf8).write(to: unsupported.appendingPathComponent("config.yaml"))
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
            }
        }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("registry"))
        let appData = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let logs = try SupervisorAppLogs(directory: directory.appendingPathComponent("app-logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(at: jobsDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let supervisorLog = try SupervisorLog(directory: directory.appendingPathComponent("supervisor-log"))
        let runtime = SupervisorAppRuntime(
            registry: registry, data: appData, launch: { _, _ in EndpointAppGuest() },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) }, report: { _ in }
        )
        try await runtime.activate()
        await endpoint.attach(runtime: runtime, jobs: appJobs, logs: logs, report: { message in
            do { try supervisorLog.record(message) }
            catch { XCTFail("Unable to record app metadata rejection") }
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
        let validate = await endpoint.response(to: request(
            "/addons/core_example/options/validate", method: "POST", body: #"{"key":"preview"}"#
        ))
        XCTAssertEqual(validate.status, 200)
        let validation = try XCTUnwrap(try data(validate)["data"] as? [String: Any])
        XCTAssertEqual(validation["valid"] as? Bool, true)
        XCTAssertEqual(validation["message"] as? String, "")
        XCTAssertTrue(validation["pwned"] is NSNull)
        let invalidValidation = await endpoint.response(to: request(
            "/addons/core_example/options/validate", method: "POST", body: #"{"key":42}"#
        ))
        XCTAssertEqual(invalidValidation.status, 200)
        let invalidResult = try XCTUnwrap(try data(invalidValidation)["data"] as? [String: Any])
        XCTAssertEqual(invalidResult["valid"] as? Bool, false)
        XCTAssertEqual(invalidResult["message"] as? String, "Invalid app option: key.")
        let emptyValidation = await endpoint.response(to: request(
            "/addons/core_example/options/validate", method: "POST", body: "{}"
        ))
        XCTAssertEqual(emptyValidation.status, 200)
        XCTAssertEqual((try data(emptyValidation)["data"] as? [String: Any])?["valid"] as? Bool, true)
        let malformedValidation = await endpoint.response(to: request(
            "/addons/core_example/options/validate", method: "POST", body: "[]"
        ))
        XCTAssertEqual(malformedValidation.status, 400)
        let missingValidation = await endpoint.response(to: request(
            "/addons/core_missing/options/validate", method: "POST", body: "{}"
        ))
        XCTAssertEqual(missingValidation.status, 404)
        let beforeOptions = try await registry.get("core_example")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: try XCTUnwrap(beforeOptions?.options)) as? [String: String], [:])
        let start = await endpoint.response(to: request("/addons/core_example/start", method: "POST"))
        XCTAssertEqual(start.status, 200)
        let options = await endpoint.response(to: request(
            "/addons/core_example/options", method: "POST", body: #"{"options":{"key":"value"}}"#
        ))
        XCTAssertEqual(options.status, 200)
        let invalidOptions = await endpoint.response(to: request(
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
        try Data("""
        name: Example
        slug: example
        version: "2"
        arch: [aarch64]
        image: ghcr.io/example/app
        schema:
          key: int?
        """.utf8).write(to: directory.appendingPathComponent("catalog/repositories/core/example/config.yaml"))
        let currentOptions = await endpoint.response(to: request(
            "/addons/core_example/options", method: "POST", body: #"{"options":{"key":"value"}}"#
        ))
        XCTAssertEqual(currentOptions.status, 200)
        let currentValidation = await endpoint.response(to: request(
            "/addons/core_example/options/validate", method: "POST", body: "{}"
        ))
        XCTAssertEqual(currentValidation.status, 200)
        XCTAssertEqual((try data(currentValidation)["data"] as? [String: Any])?["valid"] as? Bool, true)
        let changedSchemaValidation = await endpoint.response(to: request(
            "/addons/core_example/options/validate", method: "POST", body: #"{"key":42}"#
        ))
        XCTAssertEqual(changedSchemaValidation.status, 200)
        XCTAssertEqual((try data(changedSchemaValidation)["data"] as? [String: Any])?["valid"] as? Bool, false)
        let incompatible = await endpoint.response(to: request("/store/addons/core_example/update", method: "POST"))
        XCTAssertEqual(incompatible.status, 400)
        try Data("""
        name: Example
        slug: example
        version: "2"
        arch: [aarch64]
        image: ghcr.io/example/app
        schema:
          key: str?
        """.utf8).write(to: directory.appendingPathComponent("catalog/repositories/core/example/config.yaml"))
        let update = await endpoint.response(to: request("/store/addons/core_example/update", method: "POST"))
        XCTAssertEqual(update.status, 200)
        let updated = try await registry.get("core_example")
        XCTAssertEqual(updated?.version, "2")
        XCTAssertEqual(updated?.state, .running)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: try XCTUnwrap(updated?.options)) as? [String: String],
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
        let ranged = await endpoint.response(to: SupervisorHTTPRequest(
            method: "GET", target: "/addons/core_example/logs", range: "entries=\(cursor):1:1", body: Data()
        ))
        XCTAssertEqual(ranged.status, 200)
        guard case .data(let rangedBytes) = ranged.body else { return XCTFail("Expected paged log data") }
        XCTAssertEqual(String(decoding: rangedBytes, as: UTF8.self), "new output\n")
        let badQuery = await endpoint.response(to: request("/addons/core_example/logs?invalid=1"))
        XCTAssertEqual(badQuery.status, 400)
        let uninstall = await endpoint.response(to: request(
            "/addons/core_example/uninstall", method: "POST", body: #"{"remove_config":true}"#
        ))
        XCTAssertEqual(uninstall.status, 200)
        let removed = try await registry.get("core_example")
        XCTAssertNil(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("data/core_example").path))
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
            let response = await endpoint.response(to: request(
                "/store/repositories", method: "POST",
                body: #"{"repository":"\#(repository)"}"#
            ))
            XCTAssertEqual(response.status, 400)
        }
    }

    func testRepositoryDeletionAcceptsEmptyJSONFromHomeAssistant() async throws {
        let endpoint = try makeEndpoint()
        for body in ["", "{}"] {
            let response = await endpoint.response(to: request(
                "/store/repositories/12345678", method: "DELETE", body: body
            ))
            XCTAssertEqual(response.status, 404)
        }
        let invalid = await endpoint.response(to: request(
            "/store/repositories/12345678", method: "DELETE", body: #"{"unexpected":true}"#
        ))
        XCTAssertEqual(invalid.status, 400)
    }

    func testRepositoryPreferencesReconcileAndTrackHomeAssistantChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = directory.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: fixture.appendingPathComponent(".git"),
                                                withIntermediateDirectories: true)
        try Data("name: Example\nurl: https://example.com/apps\nmaintainer: Example\n".utf8)
            .write(to: fixture.appendingPathComponent("repository.yaml"))
        let endpoint = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("apps"),
                                                  repositoryPreferences: .suite(suite)) { arguments in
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
        let added = await endpoint.response(to: request(
            "/store/repositories", method: "POST", body: #"{"repository":"https://example.com/second"}"#
        ))
        XCTAssertEqual(added.status, 200)
        XCTAssertEqual(defaults.stringArray(forKey: "AppRepositories"), [first, second])
        try await endpoint.reconcileRepositories([second])
        let after = await endpoint.response(to: request("/store/repositories"))
        let remaining = try XCTUnwrap(try data(after)["data"] as? [[String: Any]])
        XCTAssertFalse(remaining.contains { $0["source"] as? String == first })
        XCTAssertTrue(remaining.contains { $0["source"] as? String == second })
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("apps/repositories.plist").path))
    }

    func testRouterDispatchesAppRoutesToCatalog() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logsDirectory = directory.appendingPathComponent("logs")
        let jobsDirectory = directory.appendingPathComponent("jobs")
        let backupsDirectory = directory.appendingPathComponent("backups")
        for path in [logsDirectory, jobsDirectory, backupsDirectory] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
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
        try Data("""
        name: Example
        slug: example
        version: "1.2.3"
        arch:
          - aarch64
        image: ghcr.io/example/app
        """.utf8).write(to: file)

        let config = try XCTUnwrap(SupervisorAppsEndpoint.readMapping(file))
        XCTAssertEqual(config["name"] as? String, "Example")
        XCTAssertEqual(config["slug"] as? String, "example")
        XCTAssertEqual(config["arch"] as? [String], ["aarch64"])
    }

    func testOfficialCatalogWithoutRepositoryManifestAndDifferentFolderNames() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture")
        for (folder, slug) in [("silabs-multiprotocol", "silabs_multiprotocol"),
                               ("speech_to_phrase", "speech-to-phrase")] {
            let app = fixture.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try Data("""
            name: Example
            slug: \(slug)
            description: Example app
            version: "1.0"
            arch: [aarch64]
            image: ghcr.io/example/app
            """.utf8).write(to: app.appendingPathComponent("config.yaml"))
        }
        try FileManager.default.createDirectory(at: fixture.appendingPathComponent(".git"),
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
        XCTAssertEqual(apps.compactMap { $0["slug"] as? String }.sorted(),
                       ["core_silabs_multiprotocol", "core_speech-to-phrase"])

        let reload = await endpoint.response(to: request("/store/reload", method: "POST"))
        XCTAssertEqual(reload.status, 200)
        let detail = await endpoint.response(to: request("/store/addons/core_silabs_multiprotocol"))
        XCTAssertEqual(detail.status, 200)
        let definition = try await endpoint.definition(for: "core_silabs_multiprotocol")
        XCTAssertEqual(definition.image, "ghcr.io/example/app:1.0")
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        let ownInfo = await endpoint.selfInfo(for: record)
        let ownDetails = try XCTUnwrap(try data(ownInfo)["data"] as? [String: Any])
        XCTAssertEqual(ownDetails["installed"] as? Bool, true)
        XCTAssertEqual(ownDetails["state"] as? String, "started")
        XCTAssertEqual(ownDetails["version"] as? String, "1.0")
    }

    func testCustomRepositoryStillRequiresMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let endpoint = try SupervisorAppsEndpoint(directory: directory) { arguments in
            if arguments.first == "clone", let destination = arguments.last {
                try FileManager.default.createDirectory(at: URL(fileURLWithPath: destination),
                                                        withIntermediateDirectories: true)
            }
        }
        let response = await endpoint.response(to: request(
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
        try FileManager.default.createDirectory(at: fixture.appendingPathComponent(".git"),
                                                withIntermediateDirectories: true)
        try Data("""
        name: Example
        slug: example
        description: Example app
        version: "1.0"
        arch: [aarch64]
        options:
          enabled: true
        """.utf8).write(to: app.appendingPathComponent("config.yaml"))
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
            ("changelog", Data("App changelog".utf8), "text/plain")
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
              let value = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}
