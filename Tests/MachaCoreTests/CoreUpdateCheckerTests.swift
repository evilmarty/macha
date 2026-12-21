import Foundation
import XCTest

@testable import MachaCore

final class CoreUpdateCheckerTests: XCTestCase {
    func testCoreVersionParsingAndOrdering() {
        XCTAssertEqual(CoreVersion("2026.12.0")?.rawValue, "2026.12.0")
        XCTAssertEqual(CoreVersion("2026.12.3")?.rawValue, "2026.12.3")
        XCTAssertEqual(CoreVersion("2026.12.0b1")?.rawValue, "2026.12.0b1")
        XCTAssertEqual(CoreVersion("2026.12.0.dev20261201")?.rawValue, "2026.12.0.dev20261201")
        XCTAssertNil(CoreVersion(""))
        XCTAssertNil(CoreVersion("latest"))
        XCTAssertNil(CoreVersion("2026.12"))
        XCTAssertNil(CoreVersion("2026.12.0-foo"))

        // Minimum supported policy: >= 2026.12.0
        XCTAssertFalse(CoreVersion.isSupported("2025.12.9"))
        XCTAssertFalse(CoreVersion.isSupported("2026.11.9"))
        XCTAssertFalse(CoreVersion.isSupported("2026.12.0.dev20261130"))
        XCTAssertFalse(CoreVersion.isSupported("2026.12.0b1"))
        XCTAssertTrue(CoreVersion.isSupported("2026.12.0"))
        XCTAssertTrue(CoreVersion.isSupported("2026.12.1"))
        XCTAssertTrue(CoreVersion.isSupported("2027.1.0b0"))
        XCTAssertTrue(CoreVersion.isSupported("2027.1.0"))

        // Prerelease & patch ordering
        XCTAssertTrue(CoreVersion.isNewer("2026.12.0b0", than: "2026.12.0.dev20261201"))
        XCTAssertTrue(CoreVersion.isNewer("2026.12.0", than: "2026.12.0b2"))
        XCTAssertTrue(CoreVersion.isNewer("2026.12.1", than: "2026.12.0"))
        XCTAssertTrue(CoreVersion.isNewer("2027.1.0", than: "2026.12.9"))
        XCTAssertFalse(CoreVersion.isNewer("2026.12.0", than: "2026.12.0"))
        XCTAssertFalse(CoreVersion.isNewer("2026.12.0", than: "2026.12.1"))
    }

    func testCheckerDiscoversLatestVersionByChannelAndCachesOffline() async throws {
        actor FetchStub {
            var requestedURLs: [URL] = []
            var nextResult: Result<Data, Error> = .success(Data())

            func set(_ result: Result<Data, Error>) { nextResult = result }
            func fetch(_ url: URL) throws -> Data {
                requestedURLs.append(url)
                return try nextResult.get()
            }
            func urls() -> [URL] { requestedURLs }
        }

        let stub = FetchStub()
        let checker = CoreUpdateChecker(fetch: { url in
            try await stub.fetch(url)
        })

        await stub.set(.success(Data(#"{"homeassistant":{"default":"2026.12.4"}}"#.utf8)))
        let stable = try await checker.refresh(channel: "stable")
        XCTAssertEqual(stable, "2026.12.4")
        let cachedStable = await checker.currentLatestVersion()
        let internetOnline = await checker.internetAvailable()
        XCTAssertEqual(cachedStable, "2026.12.4")
        XCTAssertTrue(internetOnline)

        await stub.set(.success(Data(#"{"homeassistant":{"default":"2027.1.0b1"}}"#.utf8)))
        let beta = try await checker.refresh(channel: "beta")
        XCTAssertEqual(beta, "2027.1.0b1")

        // Offline failure preserves last known version and marks internet unavailable
        await stub.set(.failure(URLError(.notConnectedToInternet)))
        let fallback = await checker.refreshBestEffort(channel: "beta")
        XCTAssertEqual(fallback, "2027.1.0b1")
        let internetOffline = await checker.internetAvailable()
        XCTAssertFalse(internetOffline)

        let urls = await stub.urls()
        XCTAssertEqual(
            urls.map(\.absoluteString),
            [
                "https://version.home-assistant.io/stable.json",
                "https://version.home-assistant.io/beta.json",
                "https://version.home-assistant.io/beta.json",
            ])
    }

    func testCheckerRejectsUnsupportedMinimumVersionAndBuildsImageRef() async throws {
        let checker = CoreUpdateChecker(fetch: { _ in
            Data(#"{"homeassistant":{"default":"2026.11.5"}}"#.utf8)
        })
        do {
            _ = try await checker.refresh(channel: "stable")
            XCTFail("Expected unsupportedVersion error")
        } catch CoreUpdateCheckerError.unsupportedVersion(let version) {
            XCTAssertEqual(version, "2026.11.5")
        }

        XCTAssertEqual(
            CoreUpdateChecker.imageReference(for: "2026.12.4"),
            "ghcr.io/home-assistant/home-assistant:2026.12.4"
        )
        XCTAssertEqual(
            CoreUpdateChecker.imageReference(for: "2026.12.4", repository: "ghcr.io/custom/core:old"),
            "ghcr.io/custom/core:2026.12.4"
        )
    }

    func testSupervisorSetupPersistsCoreImageAcrossOptionsSaves() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(try SupervisorSetup.prepare(directory: dir), .initialize)

        try SupervisorSetup.saveCoreImage(version: "2026.12.4", digest: "sha256:abcdef", directory: dir)
        var options = try SupervisorSetup.readOptions(directory: dir)
        XCTAssertEqual(options.coreVersion, "2026.12.4")
        XCTAssertEqual(options.coreImageDigest, "sha256:abcdef")

        // Saving unrelated Supervisor options without coreVersion/coreImageDigest preserves them
        try SupervisorSetup.saveOptions(SupervisorSetup.Options(channel: "beta"), directory: dir)
        options = try SupervisorSetup.readOptions(directory: dir)
        XCTAssertEqual(options.channel, "beta")
        XCTAssertEqual(options.coreVersion, "2026.12.4")
        XCTAssertEqual(options.coreImageDigest, "sha256:abcdef")
    }

    func testStartupCoreResolutionKeepsPinnedVersionWithoutFetchingLatest() async {
        var fetchCalls = 0
        let resolution = await MachaRuntime.resolveStartupCore(
            savedVersion: "2026.12.2",
            hasExistingLegacyImage: true,
            existingLegacyImageVersion: "2026.12.1",
            configuredVersion: "2026.12.1",
            fetchLatestVersion: {
                fetchCalls += 1
                return "2026.12.3"
            }
        )
        XCTAssertEqual(fetchCalls, 0)
        XCTAssertEqual(
            resolution,
            .init(
                version: "2026.12.2",
                reference: "ghcr.io/home-assistant/home-assistant:2026.12.2",
                reuseExistingReference: nil
            ))
    }

    func testStartupCoreResolutionPreservesLegacyStableImageWithoutAutoUpdating() async {
        var fetchCalls = 0
        let fromLabel = await MachaRuntime.resolveStartupCore(
            savedVersion: nil,
            hasExistingLegacyImage: true,
            existingLegacyImageVersion: "2026.12.2",
            configuredVersion: "2026.12.1",
            fetchLatestVersion: {
                fetchCalls += 1
                return "2026.12.3"
            }
        )
        XCTAssertEqual(fetchCalls, 0)
        XCTAssertEqual(
            fromLabel,
            .init(
                version: "2026.12.2",
                reference: "ghcr.io/home-assistant/home-assistant:2026.12.2",
                reuseExistingReference: "ghcr.io/home-assistant/home-assistant:stable"
            ))

        let fromConfigured = await MachaRuntime.resolveStartupCore(
            savedVersion: nil,
            hasExistingLegacyImage: true,
            existingLegacyImageVersion: nil,
            configuredVersion: "2026.12.2",
            fetchLatestVersion: {
                fetchCalls += 1
                return "2026.12.3"
            }
        )
        XCTAssertEqual(fetchCalls, 0)
        XCTAssertEqual(
            fromConfigured,
            .init(
                version: "2026.12.2",
                reference: "ghcr.io/home-assistant/home-assistant:2026.12.2",
                reuseExistingReference: "ghcr.io/home-assistant/home-assistant:stable"
            ))
    }

    func testStartupCoreResolutionUsesConfiguredVersionWhenLegacyImageMissing() async {
        var fetchCalls = 0
        let resolution = await MachaRuntime.resolveStartupCore(
            savedVersion: nil,
            hasExistingLegacyImage: false,
            existingLegacyImageVersion: nil,
            configuredVersion: "2026.12.2",
            fetchLatestVersion: {
                fetchCalls += 1
                return "2026.12.3"
            }
        )
        XCTAssertEqual(fetchCalls, 0)
        XCTAssertEqual(
            resolution,
            .init(
                version: "2026.12.2",
                reference: "ghcr.io/home-assistant/home-assistant:2026.12.2",
                reuseExistingReference: nil
            ))
    }

    func testStartupCoreResolutionFetchesLatestOnlyOnFreshInstall() async {
        var fetchCalls = 0
        let freshOnline = await MachaRuntime.resolveStartupCore(
            savedVersion: nil,
            hasExistingLegacyImage: false,
            existingLegacyImageVersion: nil,
            configuredVersion: nil,
            fetchLatestVersion: {
                fetchCalls += 1
                return "2026.12.3"
            }
        )
        XCTAssertEqual(fetchCalls, 1)
        XCTAssertEqual(
            freshOnline,
            .init(
                version: "2026.12.3",
                reference: "ghcr.io/home-assistant/home-assistant:2026.12.3",
                reuseExistingReference: nil
            ))

        let freshOffline = await MachaRuntime.resolveStartupCore(
            savedVersion: nil,
            hasExistingLegacyImage: false,
            existingLegacyImageVersion: nil,
            configuredVersion: nil,
            fetchLatestVersion: {
                fetchCalls += 1
                return nil
            }
        )
        XCTAssertEqual(fetchCalls, 2)
        XCTAssertEqual(
            freshOffline,
            .init(
                version: CoreVersion.minimumSupportedString,
                reference: "ghcr.io/home-assistant/home-assistant:stable",
                reuseExistingReference: nil
            ))
    }

    func testCoreVersionExtractionFromConfigAndImageLabels() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let configDir = dir.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertNil(MachaRuntime.readConfiguredCoreVersion(in: dir))

        try "2026.12.2\n".write(to: configDir.appendingPathComponent(".HA_VERSION"), atomically: true, encoding: .utf8)
        XCTAssertEqual(MachaRuntime.readConfiguredCoreVersion(in: dir), "2026.12.2")

        try "2026.11.0\n".write(to: configDir.appendingPathComponent(".HA_VERSION"), atomically: true, encoding: .utf8)
        XCTAssertNil(MachaRuntime.readConfiguredCoreVersion(in: dir))

        XCTAssertEqual(
            MachaRuntime.coreVersion(fromLabels: [
                "io.hass.version": "2026.12.2", "org.opencontainers.image.version": "2026.12.1",
            ]),
            "2026.12.2"
        )
        XCTAssertEqual(
            MachaRuntime.coreVersion(fromLabels: ["org.opencontainers.image.version": "2026.12.2"]),
            "2026.12.2"
        )
        XCTAssertNil(MachaRuntime.coreVersion(fromLabels: ["io.hass.version": "2026.11.9"]))
        XCTAssertNil(MachaRuntime.coreVersion(fromLabels: nil))
    }
}
