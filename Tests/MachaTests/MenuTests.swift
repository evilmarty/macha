import AppKit
import XCTest
@testable import Macha
@testable import MachaCore

private actor DownloadingRuntime: SupervisorRuntime {
    func start(report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String] {
        report(.downloadProgress("Downloading Home Assistant Core", 0.25))
        try await Task.sleep(for: .seconds(60))
        return ["http://127.0.0.1:8123"]
    }

    func stop() async throws {}
}

private actor BurstDownloadingRuntime: SupervisorRuntime {
    private var report: (@Sendable (RuntimeEvent) -> Void)?

    func start(report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String] {
        self.report = report
        report(.downloadProgress("Downloading Home Assistant Core", 0))
        try await Task.sleep(for: .seconds(60))
        return []
    }

    func sendProgressBurst() {
        for value in 1...20_000 {
            report?(.downloadProgress("Downloading Home Assistant Core", Double(value) / 20_000))
        }
    }

    func stop() async throws {}
}

@MainActor
private final class MenuTrackingProbe {
    let delegate: AppDelegate
    let menu: NSMenu
    var didUpdate = false
    var timedOut = false
    var displayedIndicator: AppDelegate.CoreStatusIndicator?
    var openEnabled = false
    var started: TimeInterval = 0
    var elapsed: TimeInterval?

    init(delegate: AppDelegate, menu: NSMenu) {
        self.delegate = delegate
        self.menu = menu
    }

    func update() {
        delegate.updateMenu(state: .running(["http://starscream.local:8123"]),
                            launchError: nil, logsAvailable: true)
        displayedIndicator = delegate.indicator(for: .running(["http://starscream.local:8123"]))
        openEnabled = menu.items[0].isEnabled
        didUpdate = true
        menu.cancelTracking()
    }

    func cancel() {
        timedOut = true
        menu.cancelTracking()
    }

    func finishTiming() {
        elapsed = ProcessInfo.processInfo.systemUptime - started
        menu.cancelTracking()
    }
}

@MainActor
final class MenuTests: XCTestCase {
    func testLogsActionOpensCoreFileAndTracksAvailability() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("home-assistant.log")
        let store = try LogStore(directory: directory.appendingPathComponent("logs"), coreLog: file)
        var opened: [(URL, String)] = []
        var openingError: Error?
        var errors = 0
        let delegate = AppDelegate(logs: store, openLog: { url, identifier, completion in
            opened.append((url, identifier))
            completion(openingError)
        }, reportConsoleError: { _ in errors += 1 })
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }
        delegate.updateMenu(state: .stopped, launchError: nil, logsAvailable: false)
        let submenu = try XCTUnwrap(delegate.item.menu?.items[2].submenu)
        let logs = submenu.items[2]
        delegate.menuWillOpen(submenu)
        XCTAssertFalse(logs.isEnabled)

        try Data("Core log entry\n".utf8).write(to: file)
        delegate.menuWillOpen(submenu)
        XCTAssertTrue(logs.isEnabled)
        let action = try XCTUnwrap(logs.action)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: logs.target, from: logs))
        XCTAssertEqual(opened.map(\.0), [file])
        XCTAssertEqual(opened.map(\.1), ["com.apple.Console"])
        XCTAssertEqual(errors, 0)

        openingError = CocoaError(.fileReadNoPermission)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: logs.target, from: logs))
        XCTAssertEqual(errors, 1)

        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: logs.target, from: logs))
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(errors, 2)
        delegate.menuWillOpen(submenu)
        XCTAssertFalse(logs.isEnabled)
    }

    func testStatusUpdatesWhileMenuIsTracking() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }
        delegate.updateMenu(state: .starting("Waiting for Core to respond"), launchError: nil, logsAvailable: true)
        let menu = try XCTUnwrap(delegate.item.menu)
        let probe = MenuTrackingProbe(delegate: delegate, menu: menu)

        let update = Timer(timeInterval: 0.1, repeats: false) { _ in
            Task { @MainActor in probe.update() }
        }
        let timeout = Timer(timeInterval: 0.75, repeats: false) { _ in
            MainActor.assumeIsolated { probe.cancel() }
        }
        RunLoop.main.add(update, forMode: .eventTracking)
        RunLoop.main.add(timeout, forMode: .eventTracking)
        defer { update.invalidate(); timeout.invalidate() }
        menu.popUp(positioning: nil, at: NSPoint(x: 50, y: 50), in: nil)

        XCTAssertFalse(probe.timedOut, "The state update was delayed until menu tracking ended")
        XCTAssertTrue(probe.didUpdate, "The state update did not run while the menu was open")
        XCTAssertEqual(probe.displayedIndicator, .running)
        XCTAssertTrue(probe.openEnabled)
    }

    func testMenuRespondsDuringDownloadProgressBurst() async throws {
        _ = NSApplication.shared
        let runtime = BurstDownloadingRuntime()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = try SupervisorLog(directory: directory)
        let supervisor = Supervisor(runtime: runtime, log: log)
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }
        supervisor.onChange = { state in
            delegate.updateMenu(state: state, launchError: nil, logsAvailable: false)
        }
        supervisor.start()
        for _ in 0..<200 {
            if case .downloading = supervisor.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .downloading = supervisor.state else {
            XCTFail("Download did not start")
            return
        }
        let menu = try XCTUnwrap(delegate.item.menu)
        let probe = MenuTrackingProbe(delegate: delegate, menu: menu)
        probe.started = ProcessInfo.processInfo.systemUptime
        let burst = Timer(timeInterval: 0.05, repeats: false) { _ in
            Task.detached { await runtime.sendProgressBurst() }
        }
        let close = Timer(timeInterval: 0.15, repeats: false) { _ in
            MainActor.assumeIsolated { probe.finishTiming() }
        }
        RunLoop.main.add(burst, forMode: .eventTracking)
        RunLoop.main.add(close, forMode: .eventTracking)
        defer { burst.invalidate(); close.invalidate() }
        menu.popUp(positioning: nil, at: NSPoint(x: 50, y: 50), in: nil)
        XCTAssertLessThan(try XCTUnwrap(probe.elapsed), 0.6, "Download updates delayed menu event handling")
        let closedAt = ProcessInfo.processInfo.systemUptime
        try await Task.sleep(for: .milliseconds(50))
        let delay = ProcessInfo.processInfo.systemUptime - closedAt
        XCTAssertLessThan(delay, 0.6, "Download updates delayed reopening the menu")
        try await supervisor.shutdown()
    }

    func testMenuUpdatesControlsAndErrorInPlace() throws {
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }
        delegate.updateMenu(state: .failed("First failure"), launchError: nil, logsAvailable: true)
        let menu = try XCTUnwrap(delegate.item.menu)
        let submenu = try XCTUnwrap(menu.items[2].submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Start", "Restart", "Logs", "", "Show Error…"])

        delegate.updateMenu(state: .running(["http://starscream.local:8123"]),
                            launchError: nil, logsAvailable: true)
        XCTAssertTrue(delegate.item.menu === menu)
        XCTAssertTrue(menu.items[2].submenu === submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Stop", "Restart", "Logs"])
        XCTAssertTrue(submenu.items.allSatisfy(\.isEnabled))
        XCTAssertEqual(submenu.items[0].action.map(NSStringFromSelector), "stopCore")
        XCTAssertEqual(menu.items[0].representedObject as? String, "http://starscream.local:8123")

        delegate.updateMenu(state: .stopped, launchError: nil, logsAvailable: false)
        XCTAssertFalse(menu.items[0].isEnabled)
        XCTAssertNil(menu.items[0].representedObject)
        XCTAssertEqual(submenu.items[0].title, "Start")
        XCTAssertEqual(submenu.items[0].action.map(NSStringFromSelector), "startCore")
        XCTAssertFalse(submenu.items[1].isEnabled)
        XCTAssertFalse(submenu.items[2].isEnabled)

        delegate.updateMenu(state: .failed("Another failure"), launchError: nil, logsAvailable: true)
        XCTAssertNil(menu.items[2].badge)
        XCTAssertEqual(delegate.indicator(for: .failed("Another failure")), .stopped)
        XCTAssertNotNil(menu.items[2].image)
        XCTAssertEqual(submenu.items.map(\.title), ["Start", "Restart", "Logs", "", "Show Error…"])
    }

    func testRunningMenuUsesPreferredAddressAndCoreControls() throws {
        let delegate = AppDelegate()
        let menu = delegate.makeMenu(
            state: .running(["http://starscream.local:8123", "http://127.0.0.1:8123"]),
            launchError: nil, logsAvailable: true
        )

        XCTAssertEqual(menu.items.map(\.title), ["Open in browser", "", "Core", "", "Quit"])
        XCTAssertTrue(menu.items[1].isSeparatorItem)
        XCTAssertTrue(menu.items[3].isSeparatorItem)
        XCTAssertTrue(menu.items[0].isEnabled)
        XCTAssertEqual(menu.items[0].representedObject as? String, "http://starscream.local:8123")
        XCTAssertNil(menu.items[2].badge)
        XCTAssertNotNil(menu.items[2].image)
        XCTAssertEqual(delegate.indicator(for: .running([])), .running)
        let submenu = try XCTUnwrap(menu.items[2].submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Stop", "Restart", "Logs"])
        XCTAssertTrue(submenu.items.allSatisfy(\.isEnabled))
        XCTAssertEqual(submenu.items[0].action.map(NSStringFromSelector), "stopCore")
        XCTAssertEqual(submenu.items[1].action.map(NSStringFromSelector), "restartCore")
        XCTAssertEqual(submenu.items[2].action.map(NSStringFromSelector), "showLogs")
    }

    func testMenuReflectsStoppedAndTransitionalStates() throws {
        let delegate = AppDelegate()
        let cases: [(CoreState, AppDelegate.CoreStatusIndicator, String, Bool)] = [
            (.stopped, .stopped, "Start", true),
            (.starting("Preparing Core"), .preparing, "Stop", false),
            (.starting("Preparing the Linux kernel"), .preparing, "Stop", false),
            (.starting("Preparing the guest runtime"), .preparing, "Stop", false),
            (.downloading("Downloading Home Assistant Core", 0.25), .downloading(0.25), "Stop", false),
            (.starting("Preparing Home Assistant Core"), .preparing, "Stop", false),
            (.starting("Initializing Supervisor backup settings"), .starting, "Stop", false),
            (.starting("Starting Core"), .starting, "Stop", false),
            (.starting("Waiting for Core to respond"), .starting, "Stop", false),
            (.starting("Restoring Home Assistant"), .starting, "Stop", false),
            (.starting("Unknown progress"), .starting, "Stop", false),
            (.stopping, .starting, "Start", false)
        ]
        for (state, indicator, action, enabled) in cases {
            let menu = delegate.makeMenu(state: state, launchError: nil, logsAvailable: true)
            XCTAssertFalse(menu.items[0].isEnabled)
            XCTAssertNil(menu.items[2].badge)
            XCTAssertNotNil(menu.items[2].image)
            XCTAssertEqual(delegate.indicator(for: state), indicator)
            let submenu = try XCTUnwrap(menu.items[2].submenu)
            XCTAssertEqual(submenu.items[0].title, action)
            XCTAssertEqual(submenu.items[0].isEnabled, enabled)
            XCTAssertFalse(submenu.items[1].isEnabled)
            XCTAssertTrue(submenu.items[2].isEnabled)
        }
        XCTAssertEqual(delegate.tooltip(for: .starting("Waiting for Core to respond")),
                       "Core: Waiting for Core to respond…")
    }

    func testStatusIndicatorsCoverAllCoreStates() {
        let delegate = AppDelegate()
        let cases: [(CoreState?, AppDelegate.CoreStatusIndicator)] = [
            (.stopped, .stopped),
            (.starting("Preparing the guest runtime"), .preparing),
            (.downloading("Downloading Home Assistant Core", 0.25), .downloading(0.25)),
            (.starting("Initializing Supervisor backup settings"), .starting),
            (.running([]), .running),
            (.stopping, .starting),
            (.failed("Core failed"), .stopped),
            (nil, .starting)
        ]
        for (state, expected) in cases {
            XCTAssertEqual(delegate.indicator(for: state), expected)
        }
    }

    func testDownloadIndicatorFillsInsideOutlineInBothAppearances() throws {
        _ = NSApplication.shared
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
            appearance.performAsCurrentDrawingAppearance {
                do {
                    let images = try [0.0, 0.25, 0.5, 1.0].map { progress in
                        let image = AppDelegate.CoreStatusIndicator.downloading(progress).image
                        let data = try XCTUnwrap(image.tiffRepresentation)
                        return try XCTUnwrap(NSBitmapImageRep(data: data))
                    }
                    let coverage = images.map { image in
                        (0..<image.pixelsHigh).reduce(0.0) { total, y in
                            total + (0..<image.pixelsWide).reduce(0.0) { row, x in
                                row + (image.colorAt(x: x, y: y)?.alphaComponent ?? 0)
                            }
                        }
                    }
                    XCTAssertGreaterThan(coverage[0], 0)
                    XCTAssertLessThan(coverage[0], coverage[1])
                    XCTAssertLessThan(coverage[1], coverage[2])
                    XCTAssertLessThan(coverage[2], coverage[3])
                } catch {
                    XCTFail("Could not render download indicator: \(error)")
                }
            }
        }
    }

    func testDownloadingCoreShowsDownloadingInsteadOfRunning() async throws {
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }
        let supervisor = Supervisor(runtime: DownloadingRuntime())
        supervisor.onChange = { state in
            delegate.updateMenu(state: state, launchError: nil, logsAvailable: false)
        }
        supervisor.start()
        for _ in 0..<200 {
            if supervisor.state == .downloading("Downloading Home Assistant Core", 0.25) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(supervisor.state, .downloading("Downloading Home Assistant Core", 0.25))
        let menu = try XCTUnwrap(delegate.item.menu)
        XCTAssertNil(menu.items[2].badge)
        XCTAssertNotNil(menu.items[2].image)
        XCTAssertEqual(delegate.indicator(for: supervisor.state), .downloading(0.25))
        XCTAssertEqual(delegate.tooltip(for: supervisor.state), "Core: Downloading Home Assistant Core… 25%")
        XCTAssertFalse(menu.items[0].isEnabled)
        try await supervisor.shutdown()
    }

    func testFailureKeepsErrorActionAndUnavailableLogsAreDisabled() throws {
        let delegate = AppDelegate()
        let failed = delegate.makeMenu(state: .failed("Core failed"), launchError: nil, logsAvailable: true)
        XCTAssertFalse(failed.items[0].isEnabled)
        XCTAssertEqual(delegate.indicator(for: .failed("Core failed")), .stopped)
        let submenu = try XCTUnwrap(failed.items[2].submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Start", "Restart", "Logs", "", "Show Error…"])
        XCTAssertTrue(submenu.items[0].isEnabled)
        XCTAssertEqual(submenu.items[4].action.map(NSStringFromSelector), "showError")

        let unavailable = delegate.makeMenu(state: nil, launchError: "Unavailable", logsAvailable: false)
        XCTAssertEqual(delegate.indicator(for: nil), .starting)
        let unavailableSubmenu = try XCTUnwrap(unavailable.items[2].submenu)
        XCTAssertFalse(unavailableSubmenu.items[0].isEnabled)
        XCTAssertFalse(unavailableSubmenu.items[2].isEnabled)
        XCTAssertEqual(unavailableSubmenu.items.last?.title, "Show Error…")
    }

    func testOpenIsDisabledWithoutAUsableRunningAddress() {
        let delegate = AppDelegate()
        for addresses in [[], ["not a URL"]] {
            let menu = delegate.makeMenu(state: .running(addresses), launchError: nil, logsAvailable: true)
            XCTAssertFalse(menu.items[0].isEnabled)
        }
    }
}
