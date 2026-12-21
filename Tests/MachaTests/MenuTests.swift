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
        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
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
        let delegate = AppDelegate(
            logs: store,
            openLog: { url, identifier, completion in
                opened.append((url, identifier))
                completion(openingError)
            }, reportConsoleError: { _ in errors += 1 })
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }
        delegate.updateMenu(state: .stopped, launchError: nil, logsAvailable: false)
        let submenu = try XCTUnwrap(delegate.item.menu?.items[2].submenu)
        let logs = submenu.items[3]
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

    func testSupervisorLogsActionOpensSupervisorFileAndTracksAvailability() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logsDir = directory.appendingPathComponent("logs")
        let file = logsDir.appendingPathComponent("supervisor.log")
        let store = try LogStore(directory: logsDir)
        var opened: [(URL, String)] = []
        var openingError: Error?
        var errors = 0
        let delegate = AppDelegate(
            logs: store,
            openLog: { url, identifier, completion in
                opened.append((url, identifier))
                completion(openingError)
            }, reportConsoleError: { _ in errors += 1 })
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }
        delegate.updateMenu(state: .stopped, launchError: nil, logsAvailable: false)
        let menu = try XCTUnwrap(delegate.item.menu)
        let logs = menu.items[4]
        XCTAssertEqual(logs.title, "Logs")
        delegate.menuWillOpen(menu)
        XCTAssertFalse(logs.isEnabled)

        try Data("Supervisor log entry\n".utf8).write(to: file)
        delegate.menuWillOpen(menu)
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
        delegate.menuWillOpen(menu)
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
        defer {
            update.invalidate()
            timeout.invalidate()
        }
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
        defer {
            burst.invalidate()
            close.invalidate()
        }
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
        XCTAssertEqual(submenu.items.map(\.title), ["Start", "Restart", "", "Logs", "", "Show Error…"])

        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
            launchError: nil, logsAvailable: true)
        XCTAssertTrue(delegate.item.menu === menu)
        XCTAssertTrue(menu.items[2].submenu === submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Stop", "Restart", "", "Logs"])
        XCTAssertTrue(submenu.items.filter { !$0.isSeparatorItem }.allSatisfy(\.isEnabled))
        XCTAssertEqual(submenu.items[0].action.map(NSStringFromSelector), "stopCore")
        XCTAssertEqual(menu.items[0].representedObject as? String, "http://starscream.local:8123")

        delegate.updateMenu(state: .stopped, launchError: nil, logsAvailable: false)
        XCTAssertFalse(menu.items[0].isEnabled)
        XCTAssertNil(menu.items[0].representedObject)
        XCTAssertEqual(submenu.items[0].title, "Start")
        XCTAssertEqual(submenu.items[0].action.map(NSStringFromSelector), "startCore")
        XCTAssertFalse(submenu.items[1].isEnabled)
        XCTAssertFalse(submenu.items[3].isEnabled)

        delegate.updateMenu(state: .failed("Another failure"), launchError: nil, logsAvailable: true)
        XCTAssertNil(menu.items[2].badge)
        XCTAssertEqual(delegate.indicator(for: .failed("Another failure")), .failed)
        XCTAssertNotNil(menu.items[2].image)
        XCTAssertEqual(submenu.items.map(\.title), ["Start", "Restart", "", "Logs", "", "Show Error…"])
    }

    func testRunningMenuUsesPreferredAddressAndCoreControls() throws {
        let delegate = AppDelegate()
        let menu = delegate.makeMenu(
            state: .running(["http://starscream.local:8123", "http://127.0.0.1:8123"]),
            launchError: nil, logsAvailable: true
        )

        XCTAssertEqual(
            menu.items.map(\.title),
            ["Open in browser", "", "Core", "", "Logs", "Preferences…", "Check for Updates…", "", "Quit"])
        XCTAssertTrue(menu.items[1].isSeparatorItem)
        XCTAssertTrue(menu.items[3].isSeparatorItem)
        XCTAssertEqual(menu.items[4].keyEquivalent, "")
        XCTAssertEqual(menu.items[4].action.map(NSStringFromSelector), "showSupervisorLogs")
        XCTAssertEqual(menu.items[5].keyEquivalent, "")
        XCTAssertEqual(menu.items[5].action.map(NSStringFromSelector), "openPreferences")
        XCTAssertEqual(menu.items[6].keyEquivalent, "")
        XCTAssertEqual(menu.items[6].action.map(NSStringFromSelector), "checkForMachaUpdates")
        XCTAssertTrue(menu.items[7].isSeparatorItem)
        XCTAssertEqual(menu.items[8].keyEquivalent, "")
        XCTAssertTrue(menu.items[0].isEnabled)
        XCTAssertEqual(menu.items[0].representedObject as? String, "http://starscream.local:8123")
        XCTAssertNil(menu.items[2].badge)
        XCTAssertNotNil(menu.items[2].image)
        XCTAssertEqual(delegate.indicator(for: .running([])), .running)
        let submenu = try XCTUnwrap(menu.items[2].submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Stop", "Restart", "", "Logs"])
        XCTAssertTrue(submenu.items[2].isSeparatorItem)
        XCTAssertTrue(submenu.items.filter { !$0.isSeparatorItem }.allSatisfy(\.isEnabled))
        XCTAssertEqual(submenu.items[0].action.map(NSStringFromSelector), "stopCore")
        XCTAssertEqual(submenu.items[1].action.map(NSStringFromSelector), "restartCore")
        XCTAssertEqual(submenu.items[3].action.map(NSStringFromSelector), "showLogs")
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
            (.starting("Unknown progress"), .starting, "Stop", false),
            (.stopping, .starting, "Start", false),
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
            XCTAssertTrue(submenu.items[3].isEnabled)
        }
        XCTAssertEqual(
            delegate.tooltip(for: .starting("Waiting for Core to respond")),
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
            (.failed("Core failed"), .failed),
            (nil, .stopped),
        ]
        for (state, expected) in cases {
            XCTAssertEqual(delegate.indicator(for: state), expected)
        }
        XCTAssertEqual(delegate.indicator(for: nil, launchError: "Launch failed"), .failed)
    }

    func testStatusIndicatorColorsUseGrayForStoppedOrPreparingAndRedForFailed() throws {
        _ = NSApplication.shared
        func centerColor(of indicator: AppDelegate.CoreStatusIndicator) throws -> NSColor {
            let data = try XCTUnwrap(indicator.image.tiffRepresentation)
            let rep = try XCTUnwrap(NSBitmapImageRep(data: data))
            let color = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2))
            return try XCTUnwrap(color.usingColorSpace(.sRGB))
        }

        let stoppedColor = try centerColor(of: .stopped)
        let preparingColor = try centerColor(of: .preparing)
        let failedColor = try centerColor(of: .failed)

        // Stopped and preparing render as neutral grey (R ≈ G ≈ B)
        XCTAssertEqual(stoppedColor.redComponent, stoppedColor.greenComponent, accuracy: 0.05)
        XCTAssertEqual(stoppedColor.redComponent, stoppedColor.blueComponent, accuracy: 0.05)
        XCTAssertEqual(preparingColor.redComponent, stoppedColor.redComponent, accuracy: 0.01)
        XCTAssertEqual(preparingColor.greenComponent, stoppedColor.greenComponent, accuracy: 0.01)
        XCTAssertEqual(preparingColor.blueComponent, stoppedColor.blueComponent, accuracy: 0.01)

        // Failed renders as red (R significantly greater than G and B)
        XCTAssertGreaterThan(failedColor.redComponent, failedColor.greenComponent + 0.3)
        XCTAssertGreaterThan(failedColor.redComponent, failedColor.blueComponent + 0.3)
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
                            total
                                + (0..<image.pixelsWide).reduce(0.0) { row, x in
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
        XCTAssertEqual(delegate.indicator(for: .failed("Core failed")), .failed)
        let submenu = try XCTUnwrap(failed.items[2].submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Start", "Restart", "", "Logs", "", "Show Error…"])
        XCTAssertTrue(submenu.items[0].isEnabled)
        XCTAssertEqual(submenu.items[5].action.map(NSStringFromSelector), "showError")

        let unavailable = delegate.makeMenu(state: nil, launchError: "Unavailable", logsAvailable: false)
        XCTAssertEqual(delegate.indicator(for: nil, launchError: "Unavailable"), .failed)
        XCTAssertEqual(delegate.indicator(for: nil), .stopped)
        let unavailableSubmenu = try XCTUnwrap(unavailable.items[2].submenu)
        XCTAssertFalse(unavailableSubmenu.items[0].isEnabled)
        XCTAssertFalse(unavailableSubmenu.items[3].isEnabled)
        XCTAssertEqual(unavailableSubmenu.items.last?.title, "Show Error…")
    }

    func testOpenIsDisabledWithoutAUsableRunningAddress() {
        let delegate = AppDelegate()
        for addresses in [[], ["not a URL"]] {
            let menu = delegate.makeMenu(state: .running(addresses), launchError: nil, logsAvailable: true)
            XCTAssertFalse(menu.items[0].isEnabled)
        }
    }

    func testRestartRequiredShowsAttentionIndicatorForRunningCoreAndApps() {
        let delegate = AppDelegate()
        XCTAssertEqual(
            delegate.indicator(for: .running(["http://127.0.0.1:8123"]), restartRequired: true),
            .attention
        )
        XCTAssertEqual(
            delegate.indicator(for: .running(["http://127.0.0.1:8123"]), restartRequired: false),
            .running
        )
        XCTAssertEqual(
            delegate.indicator(for: .stopped, restartRequired: true),
            .stopped
        )

        let runningRestartApp = InstalledApp(slug: "core_samba", name: "Samba", state: .running, restartRequired: true)
        let stoppedRestartApp = InstalledApp(slug: "core_samba", name: "Samba", state: .stopped, restartRequired: true)
        XCTAssertEqual(delegate.indicator(for: runningRestartApp), .attention)
        XCTAssertEqual(delegate.indicator(for: stoppedRestartApp), .stopped)
    }

    func testRestartRequiredShowsDisabledMenuItemAtTopOfCoreAndAppSubmenus() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }

        let runningRestartApp = InstalledApp(
            slug: "core_samba", name: "Samba", state: .running,
            updateAvailable: true, restartRequired: true
        )
        let stoppedRestartApp = InstalledApp(
            slug: "core_ssh", name: "Terminal", state: .stopped,
            restartRequired: true
        )

        delegate.updateMenu(
            state: .running(["http://ha.local:8123"]),
            launchError: nil, logsAvailable: true,
            installedApps: [runningRestartApp, stoppedRestartApp],
            coreUpdateAvailable: false,
            coreRestartRequired: true
        )
        let menu = try XCTUnwrap(delegate.item.menu)
        let coreSubmenu = try XCTUnwrap(menu.items[2].submenu)
        XCTAssertEqual(coreSubmenu.items.map(\.title), ["Restart required", "", "Stop", "Restart", "", "Logs"])
        XCTAssertFalse(coreSubmenu.items[0].isEnabled)
        XCTAssertNil(coreSubmenu.items[0].action)
        XCTAssertTrue(coreSubmenu.items[1].isSeparatorItem)
        XCTAssertTrue(coreSubmenu.items[2].isEnabled)
        XCTAssertTrue(coreSubmenu.items[3].isEnabled)

        // Running app with both restartRequired and updateAvailable shows both at top
        let sambaSubmenu = try XCTUnwrap(menu.items[3].submenu)
        XCTAssertEqual(
            sambaSubmenu.items.map(\.title), ["Restart required", "", "Update", "", "Stop", "Restart", "", "Logs"])
        XCTAssertFalse(sambaSubmenu.items[0].isEnabled)
        XCTAssertNil(sambaSubmenu.items[0].action)
        XCTAssertTrue(sambaSubmenu.items[1].isSeparatorItem)
        XCTAssertTrue(sambaSubmenu.items[2].isEnabled)
        XCTAssertTrue(sambaSubmenu.items[3].isSeparatorItem)

        // Stopped app with restartRequired omits the restart notice
        let sshSubmenu = try XCTUnwrap(menu.items[4].submenu)
        XCTAssertEqual(sshSubmenu.items.map(\.title), ["Start", "Restart", "", "Logs"])

        // Core with both restartRequired and updateAvailable shows both at top
        delegate.updateMenu(
            state: .running(["http://ha.local:8123"]),
            launchError: nil, logsAvailable: true,
            installedApps: [runningRestartApp],
            coreUpdateAvailable: true,
            coreRestartRequired: true
        )
        XCTAssertEqual(
            coreSubmenu.items.map(\.title), ["Restart required", "", "Update", "", "Stop", "Restart", "", "Logs"])
        XCTAssertFalse(coreSubmenu.items[0].isEnabled)
        XCTAssertTrue(coreSubmenu.items[2].isEnabled)
        let currentSambaSubmenu = try XCTUnwrap(menu.items[3].submenu)

        // Clearing restartRequired removes only the restart notice and its separator in place
        let clearedApp = InstalledApp(
            slug: "core_samba", name: "Samba", state: .running,
            updateAvailable: true, restartRequired: false
        )
        delegate.updateMenu(
            state: .running(["http://ha.local:8123"]),
            launchError: nil, logsAvailable: true,
            installedApps: [clearedApp],
            coreUpdateAvailable: true,
            coreRestartRequired: false
        )
        XCTAssertEqual(coreSubmenu.items.map(\.title), ["Update", "", "Stop", "Restart", "", "Logs"])
        XCTAssertTrue(menu.items[3].submenu === currentSambaSubmenu)
        XCTAssertEqual(currentSambaSubmenu.items.map(\.title), ["Update", "", "Stop", "Restart", "", "Logs"])

        // Stopped Core omits the restart notice even if coreRestartRequired is true
        delegate.updateMenu(
            state: .stopped,
            launchError: nil, logsAvailable: true,
            installedApps: [],
            coreUpdateAvailable: false,
            coreRestartRequired: true
        )
        XCTAssertEqual(coreSubmenu.items.map(\.title), ["Start", "Restart", "", "Logs"])
    }

    func testAppsSubmenuListsInstalledAppsAndUpdatesInPlace() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logsDir = directory.appendingPathComponent("logs")
        let store = try LogStore(directory: logsDir)
        var openedLogs: [(URL, String)] = []
        var openedURLs: [URL] = []
        let delegate = AppDelegate(
            logs: store,
            openLog: { url, identifier, completion in
                openedLogs.append((url, identifier))
                completion(nil)
            }, reportConsoleError: { _ in },
            openURL: { url in
                openedURLs.append(url)
                return true
            })
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }

        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
            launchError: nil, logsAvailable: true, installedApps: [])
        let menu = try XCTUnwrap(delegate.item.menu)
        XCTAssertEqual(
            menu.items.map(\.title),
            ["Open in browser", "", "Core", "", "Logs", "Preferences…", "Check for Updates…", "", "Quit"])

        let apps: [InstalledApp] = [
            InstalledApp(slug: "core_mariadb", name: "MariaDB", state: .running),
            InstalledApp(slug: "a0d7b954_vscode", name: "Studio Code Server", state: .running, hasIngress: true),
            InstalledApp(
                slug: "core_zigbee2mqtt", name: "Zigbee2MQTT", state: .running,
                webUI: "http://[HOST]:8080/"),
            InstalledApp(slug: "core_duckdns", name: "Duck DNS", state: .stopped, hasIngress: true),
        ]
        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
            launchError: nil, logsAvailable: true, installedApps: apps)
        XCTAssertTrue(delegate.item.menu === menu)
        XCTAssertEqual(
            menu.items.map(\.title),
            [
                "Open in browser", "", "Core",
                "Duck DNS", "MariaDB", "Studio Code Server", "Zigbee2MQTT",
                "", "Logs", "Preferences…", "Check for Updates…", "", "Quit",
            ])
        let appItems = Array(menu.items[3..<7])
        XCTAssertTrue(appItems.allSatisfy(\.isEnabled))
        XCTAssertTrue(appItems.allSatisfy { $0.toolTip == nil })

        // Duck DNS is stopped and has ingress -> submenu has disabled Open in browser, enabled Start, disabled Restart, disabled Logs
        let duckSubmenu = try XCTUnwrap(appItems[0].submenu)
        XCTAssertEqual(duckSubmenu.items.map(\.title), ["Open in browser", "", "Start", "Restart", "", "Logs"])
        XCTAssertFalse(duckSubmenu.items[0].isEnabled)
        XCTAssertTrue(duckSubmenu.items[2].isEnabled)
        XCTAssertEqual(duckSubmenu.items[2].action.map(NSStringFromSelector), "startApp:")
        XCTAssertFalse(duckSubmenu.items[3].isEnabled)
        XCTAssertTrue(duckSubmenu.items[4].isSeparatorItem)
        XCTAssertFalse(duckSubmenu.items[5].isEnabled)

        // MariaDB has no UI -> submenu has Stop, Restart, separator, Logs
        let mariaSubmenu = try XCTUnwrap(appItems[1].submenu)
        XCTAssertEqual(mariaSubmenu.items.map(\.title), ["Stop", "Restart", "", "Logs"])
        XCTAssertTrue(mariaSubmenu.items[0].isEnabled)
        XCTAssertEqual(mariaSubmenu.items[0].action.map(NSStringFromSelector), "stopApp:")
        XCTAssertTrue(mariaSubmenu.items[1].isEnabled)
        XCTAssertEqual(mariaSubmenu.items[1].action.map(NSStringFromSelector), "restartApp:")
        XCTAssertTrue(mariaSubmenu.items[2].isSeparatorItem)
        XCTAssertFalse(mariaSubmenu.items[3].isEnabled)

        // App log availability updates on menuWillOpen and opens <slug>.log in Console
        let mariaLog = logsDir.appendingPathComponent("core_mariadb.log")
        try Data("MariaDB ready\n".utf8).write(to: mariaLog)
        delegate.menuWillOpen(mariaSubmenu)
        XCTAssertTrue(mariaSubmenu.items[3].isEnabled)
        XCTAssertTrue(
            NSApplication.shared.sendAction(
                try XCTUnwrap(mariaSubmenu.items[3].action),
                to: mariaSubmenu.items[3].target,
                from: mariaSubmenu.items[3]))
        XCTAssertEqual(openedLogs.map(\.0), [mariaLog])
        XCTAssertEqual(openedLogs.map(\.1), ["com.apple.Console"])

        // Studio Code Server has ingress and is running -> Open in browser opens ingress URL
        let vscodeSubmenu = try XCTUnwrap(appItems[2].submenu)
        XCTAssertEqual(vscodeSubmenu.items.map(\.title), ["Open in browser", "", "Stop", "Restart", "", "Logs"])
        let vscodeOpen = vscodeSubmenu.items[0]
        XCTAssertTrue(vscodeOpen.isEnabled)
        XCTAssertEqual(
            vscodeOpen.representedObject as? String,
            "http://starscream.local:8123/a0d7b954_vscode")
        XCTAssertTrue(
            NSApplication.shared.sendAction(
                try XCTUnwrap(vscodeOpen.action),
                to: vscodeOpen.target, from: vscodeOpen))

        // Zigbee2MQTT has webUI and is running -> Open in browser opens resolved webUI URL
        let z2mSubmenu = try XCTUnwrap(appItems[3].submenu)
        let z2mOpen = z2mSubmenu.items[0]
        XCTAssertTrue(z2mOpen.isEnabled)
        XCTAssertEqual(z2mOpen.representedObject as? String, "http://starscream.local:8080/")
        XCTAssertTrue(
            NSApplication.shared.sendAction(
                try XCTUnwrap(z2mOpen.action),
                to: z2mOpen.target, from: z2mOpen))

        XCTAssertEqual(
            openedURLs.map(\.absoluteString),
            [
                "http://starscream.local:8123/a0d7b954_vscode",
                "http://starscream.local:8080/",
            ])

        // State updates preserve app submenu identity in place
        let updatedApps = apps.map { app in
            app.slug == "core_mariadb"
                ? InstalledApp(slug: app.slug, name: app.name, state: .stopped)
                : app
        }
        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
            launchError: nil, logsAvailable: true, installedApps: updatedApps)
        XCTAssertTrue(menu.items[4].submenu === mariaSubmenu)
        XCTAssertEqual(mariaSubmenu.items[0].title, "Start")
        XCTAssertEqual(mariaSubmenu.items[0].action.map(NSStringFromSelector), "startApp:")
        XCTAssertFalse(mariaSubmenu.items[1].isEnabled)

        // Removing all apps removes them from the top-level menu in place
        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
            launchError: nil, logsAvailable: true, installedApps: [])
        XCTAssertTrue(delegate.item.menu === menu)
        XCTAssertEqual(
            menu.items.map(\.title),
            ["Open in browser", "", "Core", "", "Logs", "Preferences…", "Check for Updates…", "", "Quit"])
    }

    func testMachaUpdateMenuItemReflectsStatesAndProgress() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }

        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
            launchError: nil, logsAvailable: true)
        let menu = try XCTUnwrap(delegate.item.menu)
        let updateItem = menu.items[6]
        XCTAssertEqual(updateItem.title, "Check for Updates…")
        XCTAssertTrue(updateItem.isEnabled)
        XCTAssertEqual(updateItem.action.map(NSStringFromSelector), "checkForMachaUpdates")

        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
            launchError: nil, logsAvailable: true,
            isCheckingForMachaUpdate: true)
        XCTAssertEqual(updateItem.title, "Checking for Updates…")
        XCTAssertFalse(updateItem.isEnabled)

        let release = MachaReleaseInfo(
            version: "0.2.0",
            tag: "v0.2.0",
            assetName: "macHA-0.2.0.zip",
            downloadURL: URL(string: "https://github.com/evilmarty/macha/releases/download/v0.2.0/macHA-0.2.0.zip")!,
            sha256Digest: String(repeating: "a", count: 64),
            releaseNotesURL: URL(string: "https://github.com/evilmarty/macha/releases/tag/v0.2.0"),
            isPrerelease: false
        )
        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
            launchError: nil, logsAvailable: true,
            machaUpdateRelease: release)
        XCTAssertEqual(updateItem.title, "Update macHA (0.2.0)…")
        XCTAssertTrue(updateItem.isEnabled)

        delegate.updateMenu(
            state: .running(["http://starscream.local:8123"]),
            launchError: nil, logsAvailable: true,
            activeProgress: [0.4],
            machaUpdateRelease: release,
            isUpdatingMacha: true)
        XCTAssertEqual(updateItem.title, "Updating macHA…")
        XCTAssertFalse(updateItem.isEnabled)
        XCTAssertEqual(delegate.displayedStatusBarIcon, .progress(0.4))
    }

    func testAppStatusIndicatorsCoverAllStates() {
        let delegate = AppDelegate()
        XCTAssertEqual(delegate.indicator(for: InstalledApp.State.running), .running)
        XCTAssertEqual(delegate.indicator(for: InstalledApp.State.starting), .starting)
        XCTAssertEqual(delegate.indicator(for: InstalledApp.State.stopping), .starting)
        XCTAssertEqual(delegate.indicator(for: InstalledApp.State.stopped), .stopped)
        XCTAssertEqual(delegate.indicator(for: InstalledApp.State.interrupted), .failed)
        let interruptedWithUpdate = InstalledApp(
            slug: "core_mosquitto", name: "Mosquitto", state: .interrupted, updateAvailable: true
        )
        XCTAssertEqual(delegate.indicator(for: interruptedWithUpdate), .failed)
    }

    func testPendingUpdatesShowYellowIndicatorAndConditionalUpdateMenuItems() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()

        // Indicators show .attention (yellow) when an update is available
        XCTAssertEqual(delegate.indicator(for: .running(["http://ha.local:8123"]), updateAvailable: false), .running)
        XCTAssertEqual(delegate.indicator(for: .running(["http://ha.local:8123"]), updateAvailable: true), .attention)
        XCTAssertEqual(delegate.indicator(for: .stopped, updateAvailable: true), .stopped)

        let upToDateApp = InstalledApp(slug: "core_mosquitto", name: "Mosquitto", state: .running)
        let outdatedApp = InstalledApp(
            slug: "core_mariadb", name: "MariaDB", state: .running,
            updateAvailable: true, latestVersion: "2.8.0"
        )
        XCTAssertEqual(delegate.indicator(for: upToDateApp), .running)
        XCTAssertEqual(delegate.indicator(for: outdatedApp), .attention)

        // When no Core update is available, "Update" is omitted from Core submenu
        delegate.updateMenu(
            state: .running(["http://ha.local:8123"]),
            launchError: nil, logsAvailable: true,
            installedApps: [upToDateApp, outdatedApp],
            coreUpdateAvailable: false)
        let menu = try XCTUnwrap(delegate.item.menu)
        let coreSubmenu = try XCTUnwrap(menu.items[2].submenu)
        XCTAssertEqual(coreSubmenu.items.map(\.title), ["Stop", "Restart", "", "Logs"])

        // MariaDB (updateAvailable: true) has "Update" at top with divider; Mosquitto (updateAvailable: false) does not
        let mariaSubmenu = try XCTUnwrap(menu.items[3].submenu)
        XCTAssertEqual(mariaSubmenu.items.map(\.title), ["Update", "", "Stop", "Restart", "", "Logs"])
        XCTAssertTrue(mariaSubmenu.items[0].isEnabled)
        XCTAssertEqual(mariaSubmenu.items[0].representedObject as? String, "core_mariadb")
        XCTAssertTrue(mariaSubmenu.items[1].isSeparatorItem)
        XCTAssertTrue(mariaSubmenu.items[4].isSeparatorItem)

        let mosquittoSubmenu = try XCTUnwrap(menu.items[4].submenu)
        XCTAssertEqual(mosquittoSubmenu.items.map(\.title), ["Stop", "Restart", "", "Logs"])

        // When a Core update becomes available, "Update" appears at top of Core submenu with a divider
        delegate.updateMenu(
            state: .running(["http://ha.local:8123"]),
            launchError: nil, logsAvailable: true,
            installedApps: [upToDateApp],
            coreUpdateAvailable: true)
        XCTAssertEqual(coreSubmenu.items.map(\.title), ["Update", "", "Stop", "Restart", "", "Logs"])
        XCTAssertTrue(coreSubmenu.items[0].isEnabled)
        XCTAssertTrue(coreSubmenu.items[1].isSeparatorItem)
        XCTAssertTrue(coreSubmenu.items[4].isSeparatorItem)

        // Clearing the Core update removes "Update" and its divider again
        delegate.updateMenu(
            state: .running(["http://ha.local:8123"]),
            launchError: nil, logsAvailable: true,
            installedApps: [upToDateApp],
            coreUpdateAvailable: false)
        XCTAssertEqual(coreSubmenu.items.map(\.title), ["Stop", "Restart", "", "Logs"])
    }

    func testPreferencesWindowConfiguresResetsAndCommunicatesRestart() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let customMedia = root.appendingPathComponent("custom-media", isDirectory: true)
        let customBackup = root.appendingPathComponent("custom-backup", isDirectory: true)
        let nonPrivateSSL = root.appendingPathComponent("open-ssl", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: customMedia, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755])
        try FileManager.default.createDirectory(
            at: customBackup, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755])
        try FileManager.default.createDirectory(
            at: nonPrivateSSL, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: root) }

        var observedOrigins: [SharedFolderOrigins] = []
        var restartRequests: [(Bool, [String])] = []
        let mediaApp = InstalledApp(
            slug: "core_media_app", name: "Media App", state: .running,
            sharedFolders: [.media])
        let backupApp = InstalledApp(
            slug: "core_backup_app", name: "Backup App", state: .running,
            sharedFolders: [.backup])
        let controller = PreferencesWindowController(
            dataDirectory: root,
            defaults: defaults,
            initialOrigins: .default,
            coreState: .running(["http://127.0.0.1:8123"]),
            installedApps: [mediaApp, backupApp],
            onOriginsChange: { observedOrigins.append($0) },
            onRestart: { restartCore, slugs in restartRequests.append((restartCore, slugs)) }
        )
        defer { controller.close() }

        XCTAssertFalse(controller.isRestartButtonVisible)
        let mediaPopUp = try XCTUnwrap(controller.popUpButton(for: .media))
        XCTAssertNotNil(controller.popUpButton(for: .share))
        XCTAssertNotNil(controller.popUpButton(for: .backup))
        XCTAssertNil(controller.popUpButton(for: .ssl))
        XCTAssertNil(controller.popUpButton(for: .appConfigs))
        XCTAssertEqual(mediaPopUp.itemTitles, ["Default", "", "Other…"])
        XCTAssertEqual(mediaPopUp.titleOfSelectedItem, "Default")

        // Selecting a valid custom media folder while Core and a media-using app are running shows Restart Core & Apps.
        XCTAssertTrue(controller.selectFolder(customMedia, for: .media))
        XCTAssertNil(controller.validationError)
        XCTAssertEqual(controller.origins.customURL(for: .media)?.path, customMedia.standardizedFileURL.path)
        XCTAssertEqual(mediaPopUp.itemTitles, ["custom-media", "Default", "", "Other…"])
        XCTAssertEqual(mediaPopUp.titleOfSelectedItem, "custom-media")
        XCTAssertEqual(observedOrigins.count, 1)
        XCTAssertTrue(controller.canRestartAffected)
        XCTAssertEqual(controller.restartButtonTitle, "Restart Core & Apps")
        XCTAssertEqual(
            try MachaPreferences(defaults: defaults).sharedFolderOrigins.customURL(for: .media)?.path,
            customMedia.standardizedFileURL.path
        )

        // Changing back to Default before restarting hides the restart button again.
        controller.resetFolder(.media)
        XCTAssertFalse(controller.isRestartButtonVisible)
        XCTAssertTrue(controller.selectFolder(customMedia, for: .media))
        XCTAssertTrue(controller.canRestartAffected)
        XCTAssertEqual(controller.restartButtonTitle, "Restart Core & Apps")

        // Clicking restart requests Core + affected app slugs, immediately shows disabled Restarting… + spinner
        // without duplicate notice text, stays in Restarting… even while affected apps haven't stopped yet,
        // then hides the button once running again.
        controller.restartAffected()
        XCTAssertEqual(restartRequests.count, 1)
        XCTAssertEqual(restartRequests[0].0, true)
        XCTAssertEqual(restartRequests[0].1, ["core_media_app"])
        XCTAssertTrue(controller.isRestartButtonVisible)
        XCTAssertFalse(controller.canRestartAffected)
        XCTAssertTrue(controller.isRestartSpinnerVisible)
        XCTAssertFalse(controller.isRestartNoticeVisible)
        XCTAssertEqual(controller.restartButtonTitle, "Restarting…")
        controller.updateRuntimeState(
            coreState: .stopping,
            installedApps: [mediaApp, backupApp]
        )
        XCTAssertTrue(controller.isRestartButtonVisible)
        XCTAssertFalse(controller.canRestartAffected)
        XCTAssertTrue(controller.isRestartSpinnerVisible)
        XCTAssertFalse(controller.isRestartNoticeVisible)
        XCTAssertEqual(controller.restartButtonTitle, "Restarting…")
        controller.updateRuntimeState(
            coreState: .running(["http://127.0.0.1:8123"]),
            installedApps: [mediaApp, backupApp]
        )
        XCTAssertFalse(controller.isRestartButtonVisible)
        XCTAssertFalse(controller.isRestartSpinnerVisible)
        XCTAssertTrue(controller.isRestartNoticeVisible)

        // Selecting a non-private folder for /ssl fails validation and does not overwrite saved preferences.
        XCTAssertFalse(controller.selectFolder(nonPrivateSSL, for: .ssl))
        XCTAssertNotNil(controller.validationError)
        XCTAssertNil(controller.origins.customURL(for: .ssl))
        XCTAssertEqual(observedOrigins.count, 3)

        // Changing /backup while Core and backupApp are running only affects backupApp (not Core).
        XCTAssertTrue(controller.selectFolder(customBackup, for: .backup))
        XCTAssertTrue(controller.canRestartAffected)
        XCTAssertEqual(controller.restartButtonTitle, "Restart App")
        controller.restartAffected()
        XCTAssertEqual(restartRequests.count, 2)
        XCTAssertEqual(restartRequests[1].0, false)
        XCTAssertEqual(restartRequests[1].1, ["core_backup_app"])
        controller.updateRuntimeState(
            coreState: .running(["http://127.0.0.1:8123"]),
            installedApps: [
                mediaApp,
                InstalledApp(slug: "core_backup_app", name: "Backup App", state: .stopping, sharedFolders: [.backup]),
            ]
        )
        XCTAssertTrue(controller.isRestartButtonVisible)
        XCTAssertFalse(controller.canRestartAffected)
        controller.updateRuntimeState(
            coreState: .running(["http://127.0.0.1:8123"]),
            installedApps: [mediaApp, backupApp]
        )
        XCTAssertFalse(controller.isRestartButtonVisible)

        // Resetting each folder back to Default clears UserDefaults.
        controller.updateRuntimeState(coreState: .stopped, installedApps: [])
        controller.resetFolder(.backup)
        XCTAssertNil(controller.origins.customURL(for: .backup))
        XCTAssertNotNil(controller.origins.customURL(for: .media))
        controller.resetFolder(.media)
        XCTAssertEqual(mediaPopUp.itemTitles, ["Default", "", "Other…"])
        XCTAssertEqual(controller.origins, .default)
        XCTAssertNil(defaults.object(forKey: MachaPreferences.sharedFolderOriginsKey))
        XCTAssertFalse(controller.isRestartButtonVisible)
    }

    func testPreferencesMenuActionOpensWindow() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let delegate = AppDelegate(
            defaults: defaults,
            dataDirectory: root,
            openLog: { _, _, completion in completion(nil) },
            reportConsoleError: { _ in }
        )
        defer {
            delegate.preferencesWindowController?.close()
            NSStatusBar.system.removeStatusItem(delegate.item)
        }

        let menu = delegate.makeMenu(state: .stopped, launchError: nil, logsAvailable: false)
        let preferencesItem = menu.items[5]
        XCTAssertEqual(preferencesItem.title, "Preferences…")
        XCTAssertEqual(preferencesItem.keyEquivalent, "")
        let action = try XCTUnwrap(preferencesItem.action)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: preferencesItem.target, from: preferencesItem))
        XCTAssertNotNil(delegate.preferencesWindowController)
        XCTAssertEqual(delegate.preferencesWindowController?.window?.title, "Preferences")
    }

    func testPreferencesHostPowerControlTogglePersistsAndShowsDisclaimer() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        var observedPowerChanges: [Bool] = []
        let controller = PreferencesWindowController(
            dataDirectory: root,
            defaults: defaults,
            initialOrigins: .default,
            initialAllowHostPowerControl: false,
            onOriginsChange: { _ in },
            onAllowHostPowerControlChange: { observedPowerChanges.append($0) },
            onRestart: { _, _ in }
        )
        defer { controller.close() }

        XCTAssertFalse(controller.isHostPowerControlEnabled)
        XCTAssertTrue(controller.hostPowerDisclaimerText.localizedCaseInsensitiveContains("launch on boot"))
        XCTAssertTrue(controller.hostPowerDisclaimerText.localizedCaseInsensitiveContains("unavailable"))

        controller.setAllowHostPowerControl(true)
        XCTAssertTrue(controller.isHostPowerControlEnabled)
        XCTAssertEqual(observedPowerChanges, [true])
        XCTAssertTrue(try MachaPreferences(defaults: defaults).allowHostPowerControl)

        controller.setAllowHostPowerControl(false)
        XCTAssertFalse(controller.isHostPowerControlEnabled)
        XCTAssertEqual(observedPowerChanges, [true, false])
        XCTAssertFalse(try MachaPreferences(defaults: defaults).allowHostPowerControl)
    }

    func testPreferencesWiFiLocationPermissionStatesAndActions() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        var requestCount = 0
        var openSettingsCount = 0
        let controller = PreferencesWindowController(
            dataDirectory: root,
            defaults: defaults,
            initialOrigins: .default,
            initialWiFiLocationStatus: .notDetermined,
            onOriginsChange: { _ in },
            requestWiFiLocationAuthorization: { requestCount += 1 },
            openWiFiLocationSettings: { openSettingsCount += 1 },
            onRestart: { _, _ in }
        )
        defer { controller.close() }

        XCTAssertTrue(controller.isWiFiLocationBannerVisible)
        XCTAssertEqual(controller.wifiLocationBannerTitle, "Location Services needed for Wi-Fi network names")
        XCTAssertTrue(controller.wifiLocationBannerDescription.contains("Location Services"))
        XCTAssertTrue(controller.isWiFiLocationButtonVisible)
        XCTAssertEqual(controller.wifiLocationButtonTitle, "Grant Location Access…")

        let contentView = try XCTUnwrap(controller.window?.contentView)
        let mainStack = try XCTUnwrap(contentView.subviews.first as? NSStackView)
        XCTAssertTrue(mainStack.arrangedSubviews.first is NSBox)
        let heightWithBanner = contentView.frame.height

        controller.triggerWiFiLocationAction()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(openSettingsCount, 0)

        controller.updateWiFiLocationStatus(.authorized)
        XCTAssertFalse(controller.isWiFiLocationBannerVisible)
        XCTAssertFalse(controller.isWiFiLocationButtonVisible)
        XCTAssertLessThan(contentView.frame.height, heightWithBanner)
        controller.triggerWiFiLocationAction()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(openSettingsCount, 0)

        controller.updateWiFiLocationStatus(.denied)
        XCTAssertTrue(controller.isWiFiLocationBannerVisible)
        XCTAssertEqual(controller.wifiLocationBannerTitle, "Location Services denied for Wi-Fi network names")
        XCTAssertTrue(controller.isWiFiLocationButtonVisible)
        XCTAssertEqual(controller.wifiLocationButtonTitle, "Open Location Settings…")
        controller.triggerWiFiLocationAction()
        XCTAssertEqual(openSettingsCount, 1)

        controller.updateWiFiLocationStatus(.restricted)
        XCTAssertTrue(controller.isWiFiLocationBannerVisible)
        XCTAssertEqual(controller.wifiLocationBannerTitle, "Location Services restricted for Wi-Fi network names")
        XCTAssertTrue(controller.isWiFiLocationButtonVisible)
        XCTAssertEqual(controller.wifiLocationButtonTitle, "Open Location Settings…")
        controller.triggerWiFiLocationAction()
        XCTAssertEqual(openSettingsCount, 2)
    }

    func testPreferencesSerialPortConfigurationsAndRestartNotice() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let uartApp = InstalledApp(
            slug: "zigbee2mqtt",
            name: "Zigbee2MQTT",
            state: .running,
            usesUART: true
        )
        let plainApp = InstalledApp(
            slug: "mosquitto",
            name: "Mosquitto",
            state: .running,
            usesUART: false
        )

        var observedChanges: [[SerialPortConfiguration]] = []
        var restartCalls: [(Bool, [String])] = []
        let controller = PreferencesWindowController(
            dataDirectory: root,
            defaults: defaults,
            initialOrigins: .default,
            initialSerialPortConfigurations: [],
            coreState: .running(["http://localhost:8123"]),
            installedApps: [uartApp, plainApp],
            availableSerialDevices: { ["/dev/cu.usbserial-1410"] },
            onOriginsChange: { _ in },
            onSerialPortConfigurationsChange: { observedChanges.append($0) },
            onRestart: { restartCore, slugs in restartCalls.append((restartCore, slugs)) }
        )
        defer { controller.close() }

        XCTAssertTrue(controller.serialPortConfigurations.isEmpty)
        XCTAssertFalse(controller.isRestartButtonVisible)

        controller.setSerialPortEnabled(true, devicePath: "/dev/cu.usbserial-1410")
        XCTAssertEqual(
            controller.serialPortConfigurations,
            [
                SerialPortConfiguration(devicePath: "/dev/cu.usbserial-1410", baudRate: 115_200)
            ])
        XCTAssertEqual(
            observedChanges.last,
            [
                SerialPortConfiguration(devicePath: "/dev/cu.usbserial-1410", baudRate: 115_200)
            ])
        XCTAssertEqual(
            try MachaPreferences(defaults: defaults).serialPortConfigurations,
            [
                SerialPortConfiguration(devicePath: "/dev/cu.usbserial-1410", baudRate: 115_200)
            ])
        XCTAssertTrue(controller.isRestartButtonVisible)
        XCTAssertEqual(controller.restartButtonTitle, "Restart Core & Apps")

        controller.setSerialPortBaudRate(57_600, for: "/dev/cu.usbserial-1410")
        XCTAssertEqual(
            controller.serialPortConfigurations,
            [
                SerialPortConfiguration(devicePath: "/dev/cu.usbserial-1410", baudRate: 57_600)
            ])
        XCTAssertEqual(
            try MachaPreferences(defaults: defaults).serialPortConfigurations,
            [
                SerialPortConfiguration(devicePath: "/dev/cu.usbserial-1410", baudRate: 57_600)
            ])

        controller.restartAffected()
        XCTAssertEqual(restartCalls.count, 1)
        XCTAssertTrue(restartCalls[0].0)
        XCTAssertEqual(restartCalls[0].1, ["zigbee2mqtt"])

        controller.setSerialPortBaudRate(nil, for: "/dev/cu.usbserial-1410")
        XCTAssertTrue(controller.serialPortConfigurations.isEmpty)
        XCTAssertTrue(try MachaPreferences(defaults: defaults).serialPortConfigurations.isEmpty)

        XCTAssertEqual(
            PreferencesWindowController.friendlySerialDeviceName(for: "/dev/cu.Bluetooth-Incoming-Port"),
            "Bluetooth Incoming Port"
        )
        XCTAssertEqual(
            PreferencesWindowController.friendlySerialDeviceName(for: "/dev/cu.debug-console"),
            "Debug Console"
        )
        XCTAssertEqual(
            PreferencesWindowController.friendlySerialDeviceName(for: "/dev/cu.usbserial-1410"),
            "USB Serial (1410)"
        )
        XCTAssertEqual(
            PreferencesWindowController.friendlySerialDeviceName(for: "/dev/cu.usbmodem1234", connected: false),
            "USB Modem (1234) (Disconnected)"
        )
        let skyConnect = HostSerialDeviceInfo(
            devicePath: "/dev/cu.usbserial-1410",
            vendorID: 0x10C4,
            productID: 0xEA60,
            vendorName: "Nabu Casa",
            productName: "SkyConnect v1.0",
            serialNumber: "48a1b2c3"
        )
        XCTAssertEqual(
            PreferencesWindowController.friendlySerialDeviceName(
                for: "/dev/cu.usbserial-1410",
                deviceInfo: skyConnect
            ),
            "Nabu Casa SkyConnect v1.0"
        )
        XCTAssertEqual(
            PreferencesWindowController.friendlySerialDeviceName(
                for: "/dev/cu.usbserial-1410",
                deviceInfo: skyConnect,
                connected: false
            ),
            "Nabu Casa SkyConnect v1.0 (Disconnected)"
        )
    }

    func testStatusBarIconReflectsCoreRunningState() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }

        let nonRunningStates: [CoreState?] = [
            nil,
            .stopped,
            .starting("Preparing Core"),
            .stopping,
            .failed("Core failed"),
        ]
        for state in nonRunningStates {
            delegate.updateMenu(state: state, launchError: nil, logsAvailable: false)
            XCTAssertEqual(delegate.displayedStatusBarIcon, .coreStopped)
            let image = try XCTUnwrap(delegate.item.button?.image)
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.accessibilityDescription, "macHA")
        }

        delegate.updateMenu(state: .running(["http://127.0.0.1:8123"]), launchError: nil, logsAvailable: true)
        XCTAssertEqual(delegate.displayedStatusBarIcon, .coreRunning)
        let runningImage = try XCTUnwrap(delegate.item.button?.image)
        XCTAssertTrue(runningImage.isTemplate)
        XCTAssertEqual(runningImage.accessibilityDescription, "macHA")
    }

    func testStatusBarIconAggregatesProgressAndReturnsToHouseIcon() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }

        // Core downloading alone
        delegate.updateMenu(
            state: .downloading("Downloading Home Assistant Core", 0.25),
            launchError: nil, logsAvailable: false)
        XCTAssertEqual(delegate.displayedStatusBarIcon, .progress(0.25))
        XCTAssertEqual(delegate.item.button?.image?.accessibilityDescription, "macHA — 25%")

        // Two apps with concurrent progress (30% and 40% -> 35% average)
        let downloadingApp = InstalledApp(slug: "core_mosquitto", name: "Mosquitto", state: .starting, progress: 0.30)
        let backingUpApp = InstalledApp(slug: "core_mariadb", name: "MariaDB", state: .running, progress: 0.40)
        let idleApp = InstalledApp(slug: "core_duckdns", name: "Duck DNS", state: .running)
        delegate.updateMenu(
            state: .running(["http://127.0.0.1:8123"]),
            launchError: nil, logsAvailable: true,
            installedApps: [downloadingApp, backingUpApp, idleApp])
        if case .progress(let combined) = delegate.displayedStatusBarIcon {
            XCTAssertEqual(combined, 0.35, accuracy: 0.0001)
        } else {
            XCTFail("Expected aggregated progress icon")
        }
        XCTAssertEqual(delegate.indicator(for: downloadingApp), .downloading(0.30))
        XCTAssertEqual(delegate.indicator(for: backingUpApp), .downloading(0.40))

        // Core downloading + app progress + active job progress (0.20, 0.40, 0.60 -> 0.40)
        delegate.updateMenu(
            state: .downloading("Downloading Home Assistant Core", 0.20),
            launchError: nil, logsAvailable: false,
            installedApps: [backingUpApp],
            activeProgress: [0.60])
        if case .progress(let combined) = delegate.displayedStatusBarIcon {
            XCTAssertEqual(combined, 0.40, accuracy: 0.0001)
        } else {
            XCTFail("Expected aggregated progress icon")
        }

        // Clamping and non-finite filtering
        let clamped = try XCTUnwrap(
            delegate.aggregatedProgress(
                for: .running([]),
                installedApps: [InstalledApp(slug: "a", name: "A", state: .running, progress: 1.5)],
                activeProgress: [-0.5, .nan, .infinity]
            ))
        XCTAssertEqual(clamped, 0.5, accuracy: 0.0001)

        // Returns to solid house when Core is running and all progress completes
        delegate.updateMenu(
            state: .running(["http://127.0.0.1:8123"]),
            launchError: nil, logsAvailable: true,
            installedApps: [idleApp],
            activeProgress: [])
        XCTAssertEqual(delegate.displayedStatusBarIcon, .coreRunning)

        // Returns to outline house when Core is stopped and all progress completes
        delegate.updateMenu(
            state: .stopped, launchError: nil, logsAvailable: false,
            installedApps: [idleApp], activeProgress: [])
        XCTAssertEqual(delegate.displayedStatusBarIcon, .coreStopped)
    }

    func testStatusBarRadialProgressImageRendersTemplateWithIncreasingCoverage() throws {
        _ = NSApplication.shared
        let values = [0.0, 0.25, 0.5, 1.0]
        let images = try values.map { progress -> (NSImage, NSBitmapImageRep) in
            let image = try XCTUnwrap(AppDelegate.StatusBarIcon.progress(progress).image)
            XCTAssertTrue(image.isTemplate)
            let data = try XCTUnwrap(image.tiffRepresentation)
            return (image, try XCTUnwrap(NSBitmapImageRep(data: data)))
        }
        XCTAssertEqual(images[0].0.accessibilityDescription, "macHA — 0%")
        XCTAssertEqual(images[1].0.accessibilityDescription, "macHA — 25%")
        XCTAssertEqual(images[2].0.accessibilityDescription, "macHA — 50%")
        XCTAssertEqual(images[3].0.accessibilityDescription, "macHA — 100%")

        let coverage = images.map { _, bitmap in
            (0..<bitmap.pixelsHigh).reduce(0.0) { total, y in
                total
                    + (0..<bitmap.pixelsWide).reduce(0.0) { row, x in
                        row + (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0)
                    }
            }
        }
        XCTAssertGreaterThan(coverage[0], 0)
        XCTAssertLessThan(coverage[0], coverage[1])
        XCTAssertLessThan(coverage[1], coverage[2])
        XCTAssertLessThan(coverage[2], coverage[3])
    }

    func testStatusBarIconPulsesOnlyWhileStartingOrStoppingWithoutProgress() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }

        let nonPulsingStates: [CoreState?] = [
            nil,
            .stopped,
            .running(["http://127.0.0.1:8123"]),
            .failed("Core failed"),
        ]
        for state in nonPulsingStates {
            delegate.updateMenu(state: state, launchError: nil, logsAvailable: false)
            XCTAssertFalse(delegate.isStatusBarIconPulsing)
            XCTAssertNil(delegate.item.button?.layer?.animation(forKey: AppDelegate.pulseAnimationKey))
        }

        // Starting up attaches a repeating opacity pulse animation
        delegate.updateMenu(state: .starting("Preparing Core"), launchError: nil, logsAvailable: false)
        XCTAssertTrue(delegate.isStatusBarIconPulsing)
        let startAnimation = try XCTUnwrap(
            delegate.item.button?.layer?.animation(forKey: AppDelegate.pulseAnimationKey) as? CABasicAnimation
        )
        XCTAssertEqual(startAnimation.keyPath, "opacity")
        XCTAssertTrue(startAnimation.autoreverses)
        XCTAssertEqual(startAnimation.repeatCount, .infinity)
        XCTAssertFalse(startAnimation.isRemovedOnCompletion)

        // Updating startup detail keeps pulsing
        delegate.updateMenu(state: .starting("Waiting for Home Assistant"), launchError: nil, logsAvailable: false)
        XCTAssertTrue(delegate.isStatusBarIconPulsing)
        XCTAssertNotNil(delegate.item.button?.layer?.animation(forKey: AppDelegate.pulseAnimationKey))

        // Active download progress replaces pulse with radial progress icon
        delegate.updateMenu(
            state: .downloading("Downloading Home Assistant Core", 0.5),
            launchError: nil, logsAvailable: false)
        XCTAssertFalse(delegate.isStatusBarIconPulsing)
        XCTAssertNil(delegate.item.button?.layer?.animation(forKey: AppDelegate.pulseAnimationKey))

        // Active job progress during startup also suppresses pulse
        delegate.updateMenu(
            state: .starting("Restoring backup"), launchError: nil, logsAvailable: false,
            activeProgress: [0.4])
        XCTAssertFalse(delegate.isStatusBarIconPulsing)
        XCTAssertNil(delegate.item.button?.layer?.animation(forKey: AppDelegate.pulseAnimationKey))

        // Running stops pulsing
        delegate.updateMenu(state: .running(["http://127.0.0.1:8123"]), launchError: nil, logsAvailable: true)
        XCTAssertFalse(delegate.isStatusBarIconPulsing)
        XCTAssertNil(delegate.item.button?.layer?.animation(forKey: AppDelegate.pulseAnimationKey))

        // Shutting down pulses again
        delegate.updateMenu(state: .stopping, launchError: nil, logsAvailable: true)
        XCTAssertTrue(delegate.isStatusBarIconPulsing)
        XCTAssertNotNil(delegate.item.button?.layer?.animation(forKey: AppDelegate.pulseAnimationKey))

        // Stopped clears the pulse animation
        delegate.updateMenu(state: .stopped, launchError: nil, logsAvailable: true)
        XCTAssertFalse(delegate.isStatusBarIconPulsing)
        XCTAssertNil(delegate.item.button?.layer?.animation(forKey: AppDelegate.pulseAnimationKey))
    }

    func testCoreBackupAndRestoreStatusIndicatorTooltipAndSubmenuControls() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        defer { NSStatusBar.system.removeStatusItem(delegate.item) }

        let running = CoreState.running(["http://starscream.local:8123"])

        // Backup starts (indeterminate progress): pulsing status bar, distinct indicator, disabled controls
        delegate.updateMenu(
            state: running, launchError: nil, logsAvailable: true,
            coreUpdateAvailable: true, coreRestartRequired: true,
            coreBackupActivity: .backingUp(nil), activeProgress: []
        )
        let menu = try XCTUnwrap(delegate.item.menu)
        let submenu = try XCTUnwrap(menu.items[2].submenu)
        XCTAssertTrue(menu.items[0].isEnabled)
        XCTAssertEqual(
            delegate.indicator(
                for: running, updateAvailable: true,
                restartRequired: true, backupActivity: .backingUp(nil)),
            .backingUp(nil))
        XCTAssertEqual(delegate.item.button?.toolTip, "Core: Backing up…")
        XCTAssertTrue(delegate.isStatusBarIconPulsing)
        XCTAssertEqual(
            submenu.items.map(\.title),
            [
                "Backing up…", "", "Restart required", "", "Update", "", "Stop", "Restart", "", "Logs",
            ])
        XCTAssertFalse(submenu.items[0].isEnabled)
        XCTAssertNil(submenu.items[0].action)
        XCTAssertFalse(submenu.items[4].isEnabled)  // Update disabled while backing up
        XCTAssertFalse(submenu.items[6].isEnabled)  // Stop disabled while backing up
        XCTAssertFalse(submenu.items[7].isEnabled)  // Restart disabled while backing up
        XCTAssertTrue(submenu.items[9].isEnabled)  // Logs stays enabled

        // Backup reports determinate progress: updates status item in place, switches bar icon to progress
        delegate.updateMenu(
            state: running, launchError: nil, logsAvailable: true,
            coreUpdateAvailable: true, coreRestartRequired: true,
            coreBackupActivity: .backingUp(0.4), activeProgress: [0.4]
        )
        XCTAssertTrue(menu.items[2].submenu === submenu)
        XCTAssertEqual(delegate.indicator(for: running, backupActivity: .backingUp(0.4)), .backingUp(0.4))
        XCTAssertEqual(delegate.item.button?.toolTip, "Core: Backing up… 40%")
        XCTAssertEqual(submenu.items[0].title, "Backing up… 40%")
        XCTAssertEqual(delegate.displayedStatusBarIcon, .progress(0.4))
        XCTAssertFalse(delegate.isStatusBarIconPulsing)

        // Backup finishes: removes status item in place and re-enables Core lifecycle controls
        delegate.updateMenu(
            state: running, launchError: nil, logsAvailable: true,
            coreUpdateAvailable: true, coreRestartRequired: true,
            coreBackupActivity: nil, activeProgress: []
        )
        XCTAssertEqual(delegate.indicator(for: running, updateAvailable: true, restartRequired: true), .attention)
        XCTAssertEqual(delegate.item.button?.toolTip, "Core: Running")
        XCTAssertEqual(
            submenu.items.map(\.title),
            [
                "Restart required", "", "Update", "", "Stop", "Restart", "", "Logs",
            ])
        XCTAssertTrue(submenu.items[2].isEnabled)  // Update re-enabled
        XCTAssertTrue(submenu.items[4].isEnabled)  // Stop re-enabled
        XCTAssertTrue(submenu.items[5].isEnabled)  // Restart re-enabled

        // Restore while Core is restarting keeps distinct restoring indicator and disables Open in browser
        delegate.updateMenu(
            state: .starting("Restoring Home Assistant"), launchError: nil, logsAvailable: true,
            coreBackupActivity: .restoring(0.45), activeProgress: [0.45]
        )
        XCTAssertFalse(menu.items[0].isEnabled)
        XCTAssertEqual(
            delegate.indicator(
                for: .starting("Restoring Home Assistant"),
                backupActivity: .restoring(0.45)),
            .restoring(0.45))
        XCTAssertEqual(delegate.item.button?.toolTip, "Core: Restoring… 45%")
        XCTAssertEqual(submenu.items.map(\.title), ["Restoring… 45%", "", "Stop", "Restart", "", "Logs"])
        XCTAssertFalse(submenu.items[0].isEnabled)
        XCTAssertFalse(submenu.items[2].isEnabled)
        XCTAssertFalse(submenu.items[3].isEnabled)
        XCTAssertTrue(submenu.items[5].isEnabled)

        // Starting detail fallback without explicit coreBackupActivity still surfaces Restoring / Backing up
        XCTAssertEqual(delegate.indicator(for: .starting("Restoring Home Assistant")), .restoring(nil))
        XCTAssertEqual(delegate.tooltip(for: .starting("Restoring Home Assistant")), "Core: Restoring…")
        XCTAssertEqual(
            delegate.indicator(for: .starting("Backing up Home Assistant Core before update")),
            .backingUp(nil))
        XCTAssertEqual(
            delegate.tooltip(for: .starting("Backing up Home Assistant Core before update")),
            "Core: Backing up…")

        // Failure takes precedence over backup/restore activity
        XCTAssertEqual(
            delegate.indicator(
                for: .failed("Restore failed"),
                backupActivity: .restoring(0.5)),
            .failed)
        XCTAssertEqual(
            delegate.tooltip(
                for: .failed("Restore failed"),
                backupActivity: .restoring(0.5)),
            "Core: Failed")
    }

    func testPreferencesWindowDisplaysLiveBluetoothProxyStatus() throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let controller = PreferencesWindowController(
            dataDirectory: root,
            defaults: defaults,
            initialOrigins: .default,
            initialBluetoothProxyEnabled: false,
            initialBluetoothPermissionStatus: .authorized,
            initialBluetoothProxyStatus: .stopped,
            onOriginsChange: { _ in },
            onRestart: { _, _ in }
        )
        defer { controller.close() }

        XCTAssertFalse(controller.isBluetoothProxyStatusVisible)

        controller.setBluetoothProxyEnabled(true)
        XCTAssertTrue(controller.isBluetoothProxyStatusVisible)
        XCTAssertEqual(controller.bluetoothProxyStatusText, "Waiting for Core to start…")

        controller.updateBluetoothProxyStatus(
            BluetoothProxyStatus(
                isRunning: true,
                scannerState: .running,
                scannerMode: .active,
                connectedClients: 1,
                activeGATTConnections: 2,
                maxGATTConnections: 3
            ))
        XCTAssertEqual(controller.bluetoothProxyStatusText, "Connected · Active scan · 2/3 GATT")

        controller.setBluetoothProxyEnabled(false)
        XCTAssertFalse(controller.isBluetoothProxyStatusVisible)
    }
}
