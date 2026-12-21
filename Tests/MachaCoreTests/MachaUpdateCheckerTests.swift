import Foundation
import XCTest

@testable import MachaCore

final class MachaUpdateCheckerTests: XCTestCase {
    private static let sampleDigest = "37340f0d2071056763ad0b480a4f7dc006bef113d65a6b460c65bbf902338a41"

    func testMachaVersionParsingAndOrdering() {
        XCTAssertEqual(MachaVersion("0.1.0")?.rawValue, "0.1.0")
        XCTAssertEqual(MachaVersion("v0.2.0")?.rawValue, "0.2.0")
        XCTAssertEqual(MachaVersion("V1.2.3-beta.1")?.rawValue, "1.2.3-beta.1")
        XCTAssertEqual(MachaVersion("v1.0.0-rc2")?.rawValue, "1.0.0-rc2")
        XCTAssertNil(MachaVersion(""))
        XCTAssertNil(MachaVersion("latest"))
        XCTAssertNil(MachaVersion("0.1"))
        XCTAssertNil(MachaVersion("0.1.0-foo"))

        // Prerelease and SemVer ordering
        XCTAssertTrue(MachaVersion.isNewer("0.2.0-alpha.1", than: "0.2.0-dev.5"))
        XCTAssertTrue(MachaVersion.isNewer("0.2.0-beta.1", than: "0.2.0-alpha.2"))
        XCTAssertTrue(MachaVersion.isNewer("0.2.0-rc.1", than: "0.2.0-beta.9"))
        XCTAssertTrue(MachaVersion.isNewer("0.2.0", than: "0.2.0-rc.1"))
        XCTAssertTrue(MachaVersion.isNewer("v0.2.0", than: "0.1.9"))
        XCTAssertFalse(MachaVersion.isNewer("0.1.0", than: "0.1.0"))
        XCTAssertFalse(MachaVersion.isNewer("0.1.0", than: "0.2.0"))
    }

    func testCheckerFetchesByChannelAndUsesETag() async throws {
        actor FetchStub {
            var requests: [(url: URL, etag: String?)] = []
            var nextResult: Result<MachaUpdateChecker.FetchResponse, Error> = .success(
                .init(statusCode: 200, data: Data()))

            func set(_ result: Result<MachaUpdateChecker.FetchResponse, Error>) { nextResult = result }
            func fetch(_ url: URL, etag: String?) throws -> MachaUpdateChecker.FetchResponse {
                requests.append((url, etag))
                return try nextResult.get()
            }
            func history() -> [(url: URL, etag: String?)] { requests }
        }

        let stub = FetchStub()
        let checker = MachaUpdateChecker(fetch: { url, etag in
            try await stub.fetch(url, etag: etag)
        })

        let stablePayload = """
            {
              "tag_name": "v0.2.0",
              "draft": false,
              "prerelease": false,
              "html_url": "https://github.com/evilmarty/macha/releases/tag/v0.2.0",
              "assets": [
                {
                  "name": "macHA-0.2.0.zip",
                  "browser_download_url": "https://github.com/evilmarty/macha/releases/download/v0.2.0/macHA-0.2.0.zip",
                  "digest": "sha256:\(Self.sampleDigest)"
                }
              ]
            }
            """
        await stub.set(.success(.init(statusCode: 200, data: Data(stablePayload.utf8), etag: "\"etag-1\"")))

        let stable = try await checker.refresh(channel: "stable")
        XCTAssertEqual(stable.version, "0.2.0")
        XCTAssertEqual(stable.tag, "v0.2.0")
        XCTAssertEqual(stable.assetName, "macHA-0.2.0.zip")
        XCTAssertEqual(stable.sha256Digest, Self.sampleDigest)
        XCTAssertFalse(stable.isPrerelease)

        // 304 Not Modified reuses cached release and sends previous ETag
        await stub.set(.success(.init(statusCode: 304, data: Data(), etag: "\"etag-1\"")))
        let cached = try await checker.refresh(channel: "stable")
        XCTAssertEqual(cached, stable)

        // Switching to beta channel clears ETag on request and picks highest non-draft release
        let betaPayload = """
            [
              {
                "tag_name": "v0.4.0-alpha.1",
                "draft": true,
                "prerelease": true,
                "assets": [
                  {
                    "name": "macHA-0.4.0-alpha.1.zip",
                    "browser_download_url": "https://github.com/evilmarty/macha/releases/download/v0.4.0-alpha.1/macHA-0.4.0-alpha.1.zip"
                  }
                ]
              },
              {
                "tag_name": "v0.3.0-beta.2",
                "draft": false,
                "prerelease": true,
                "html_url": "https://github.com/evilmarty/macha/releases/tag/v0.3.0-beta.2",
                "assets": [
                  {
                    "name": "macHA-0.3.0-beta.2.zip",
                    "browser_download_url": "https://github.com/evilmarty/macha/releases/download/v0.3.0-beta.2/macHA-0.3.0-beta.2.zip",
                    "digest": "sha256:\(Self.sampleDigest)"
                  }
                ]
              },
              {
                "tag_name": "v0.2.0",
                "draft": false,
                "prerelease": false,
                "assets": [
                  {
                    "name": "macHA-0.2.0.zip",
                    "browser_download_url": "https://github.com/evilmarty/macha/releases/download/v0.2.0/macHA-0.2.0.zip"
                  }
                ]
              }
            ]
            """
        await stub.set(.success(.init(statusCode: 200, data: Data(betaPayload.utf8), etag: "\"etag-beta\"")))
        let beta = try await checker.refresh(channel: "beta")
        XCTAssertEqual(beta.version, "0.3.0-beta.2")
        XCTAssertTrue(beta.isPrerelease)

        // Offline failure on same channel preserves cached release
        await stub.set(.failure(URLError(.notConnectedToInternet)))
        let fallback = await checker.refreshBestEffort(channel: "beta")
        XCTAssertEqual(fallback?.version, "0.3.0-beta.2")

        let history = await stub.history()
        XCTAssertEqual(
            history.map(\.url.absoluteString),
            [
                "https://api.github.com/repos/evilmarty/macha/releases/latest",
                "https://api.github.com/repos/evilmarty/macha/releases/latest",
                "https://api.github.com/repos/evilmarty/macha/releases?per_page=20",
                "https://api.github.com/repos/evilmarty/macha/releases?per_page=20",
            ])
        XCTAssertEqual(history.map(\.etag), [nil, "\"etag-1\"", nil, "\"etag-beta\""])
    }

    func testCheckerRejectsMissingAssetAndPrereleaseOnStable() async {
        let missingAssetPayload = """
            {
              "tag_name": "v0.2.0",
              "draft": false,
              "prerelease": false,
              "assets": [
                {
                  "name": "other.zip",
                  "browser_download_url": "https://github.com/evilmarty/macha/releases/download/v0.2.0/other.zip"
                }
              ]
            }
            """
        let checker = MachaUpdateChecker(fetch: { _, _ in
            .init(statusCode: 200, data: Data(missingAssetPayload.utf8))
        })
        do {
            _ = try await checker.refresh(channel: "stable")
            XCTFail("Expected missingAsset error")
        } catch MachaUpdateCheckerError.missingAsset(let name) {
            XCTAssertEqual(name, "macHA-0.2.0.zip")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let prereleasePayload = """
            {
              "tag_name": "v0.2.0-beta.1",
              "draft": false,
              "prerelease": true,
              "assets": [
                {
                  "name": "macHA-0.2.0-beta.1.zip",
                  "browser_download_url": "https://github.com/evilmarty/macha/releases/download/v0.2.0-beta.1/macHA-0.2.0-beta.1.zip"
                }
              ]
            }
            """
        let prereleaseChecker = MachaUpdateChecker(fetch: { _, _ in
            .init(statusCode: 200, data: Data(prereleasePayload.utf8))
        })
        do {
            _ = try await prereleaseChecker.refresh(channel: "stable")
            XCTFail("Expected noEligibleRelease error")
        } catch MachaUpdateCheckerError.noEligibleRelease {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
