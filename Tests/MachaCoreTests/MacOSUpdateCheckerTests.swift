import Foundation
import XCTest

@testable import MachaCore

final class MacOSUpdateCheckerTests: XCTestCase {
    func testMacOSVersionParsingAndComparison() {
        XCTAssertEqual(MacOSVersion("26.2")?.formatted, "macOS 26.2")
        XCTAssertEqual(MacOSVersion("26.2.0")?.formatted, "macOS 26.2")
        XCTAssertEqual(MacOSVersion("26.3.1")?.formatted, "macOS 26.3.1")
        XCTAssertEqual(MacOSVersion("macOS 26.3")?.formatted, "macOS 26.3")
        XCTAssertNil(MacOSVersion("not-a-version"))
        XCTAssertNil(MacOSVersion("26"))
        XCTAssertNil(MacOSVersion("26.2.1.4"))

        XCTAssertTrue(MacOSVersion.isNewer("macOS 26.3", than: "macOS 26.2"))
        XCTAssertTrue(MacOSVersion.isNewer("macOS 26.2.1", than: "macOS 26.2"))
        XCTAssertFalse(MacOSVersion.isNewer("macOS 26.2", than: "macOS 26.2"))
        XCTAssertFalse(MacOSVersion.isNewer("macOS 26.1", than: "macOS 26.2"))
    }

    func testParseLatestMacOSVersionFindsHighestMacOSUpdateAndIgnoresNonOSUpdates() {
        let output = """
            Software Update Tool

            Finding available software
            Software Update found the following new or updated software:
            * Label: Command Line Tools for Xcode-27.0
                Title: Command Line Tools for Xcode, Version: 27.0, Size: 800000KiB, Recommended: YES,
            * Label: macOS Tahoe 26.3-25D125
                Title: macOS Tahoe 26.3, Version: 26.3, Size: 1234567KiB, Recommended: YES, Action: restart,
            * Label: macOS Tahoe 26.3.1-25D2128
                Title: macOS Tahoe 26.3.1, Version: 26.3.1, Size: 1234567KiB, Recommended: YES, Action: restart,
            * Label: Safari19.2-19.2
                Title: Safari, Version: 19.2, Size: 100000KiB, Recommended: YES,
            """

        XCTAssertEqual(
            MacOSUpdateChecker.parseLatestMacOSVersion(from: output), MacOSVersion(major: 26, minor: 3, patch: 1))
    }

    func testParseLatestMacOSVersionReturnsNilWhenNoMacOSUpdatesPresent() {
        let noUpdates = """
            Software Update Tool

            Finding available software
            No new software available.
            """
        XCTAssertNil(MacOSUpdateChecker.parseLatestMacOSVersion(from: noUpdates))

        let onlyCLT = """
            Software Update found the following new or updated software:
            * Label: Command Line Tools for Xcode-26.3
                Title: Command Line Tools for Xcode, Version: 26.3, Size: 800000KiB, Recommended: YES,
            """
        XCTAssertNil(MacOSUpdateChecker.parseLatestMacOSVersion(from: onlyCLT))
    }

    func testRefreshCachesNewerVersionAndFallsBackToInstalledWhenUpToDate() async throws {
        let sample = """
            Software Update found the following new or updated software:
            * Label: macOS Tahoe 26.3-25D125
                Title: macOS Tahoe 26.3, Version: 26.3, Size: 1234567KiB, Recommended: YES, Action: restart,
            """
        let checker = MacOSUpdateChecker(
            run: { args in
                XCTAssertEqual(args, ["--list", "--no-scan"])
                return sample
            },
            currentVersion: { .init(majorVersion: 26, minorVersion: 2, patchVersion: 0) }
        )

        let before = await checker.currentLatestVersion()
        XCTAssertNil(before)

        let latest = try await checker.refresh(scan: false)
        XCTAssertEqual(latest, "macOS 26.3")
        let cached = await checker.currentLatestVersion()
        XCTAssertEqual(cached, "macOS 26.3")

        let upToDateChecker = MacOSUpdateChecker(
            run: { args in
                XCTAssertEqual(args, ["--list"])
                return "No new software available.\n"
            },
            currentVersion: { .init(majorVersion: 26, minorVersion: 3, patchVersion: 0) }
        )
        let upToDate = try await upToDateChecker.refresh(scan: true)
        XCTAssertEqual(upToDate, "macOS 26.3")
    }

    func testRefreshBestEffortReportsFailureAndPreservesCachedVersion() async {
        final class Counter: @unchecked Sendable {
            var calls = 0
            var reported: [String] = []
        }
        let counter = Counter()
        let checker = MacOSUpdateChecker(
            run: { _ in
                counter.calls += 1
                if counter.calls == 1 {
                    return """
                        * Label: macOS Tahoe 26.3-25D125
                            Title: macOS Tahoe 26.3, Version: 26.3, Size: 1234567KiB, Recommended: YES, Action: restart,
                        """
                }
                throw MacOSUpdateCheckerError.timedOut
            },
            currentVersion: { .init(majorVersion: 26, minorVersion: 2, patchVersion: 0) },
            report: { counter.reported.append($0) }
        )

        let first = await checker.refreshBestEffort(scan: false)
        XCTAssertEqual(first, "macOS 26.3")
        let second = await checker.refreshBestEffort(scan: true)
        XCTAssertEqual(second, "macOS 26.3")
        XCTAssertEqual(counter.reported.count, 1)
    }
}
