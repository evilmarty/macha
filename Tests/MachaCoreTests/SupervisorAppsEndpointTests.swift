import Foundation
import XCTest
@testable import MachaCore

final class SupervisorAppsEndpointTests: XCTestCase {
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
