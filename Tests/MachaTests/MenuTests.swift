import AppKit
import XCTest
@testable import Macha
@testable import MachaCore

private actor DownloadingRuntime: SupervisorRuntime {
    func start(report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String] {
        report(.progress("Downloading Home Assistant Core"))
        try await Task.sleep(for: .seconds(60))
        return ["http://127.0.0.1:8123"]
    }

    func stop() async throws {}
}

@MainActor
private final class MenuTrackingProbe {
    let delegate: AppDelegate
    let menu: NSMenu
    var didUpdate = false
    var timedOut = false
    var displayedBadge: String?
    var openEnabled = false

    init(delegate: AppDelegate, menu: NSMenu) {
        self.delegate = delegate
        self.menu = menu
    }

    func update() {
        delegate.updateMenu(state: .running(["http://starscream.local:8123"]),
                            launchError: nil, logsAvailable: true)
        displayedBadge = menu.items[2].badge?.stringValue
        openEnabled = menu.items[0].isEnabled
        didUpdate = true
        menu.cancelTracking()
    }

    func cancel() {
        timedOut = true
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
        XCTAssertEqual(probe.displayedBadge, "Running")
        XCTAssertTrue(probe.openEnabled)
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
        XCTAssertEqual(menu.items[2].badge?.stringValue, "Failed")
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
        XCTAssertEqual(menu.items[2].badge?.stringValue, "Running")
        let submenu = try XCTUnwrap(menu.items[2].submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Stop", "Restart", "Logs"])
        XCTAssertTrue(submenu.items.allSatisfy(\.isEnabled))
        XCTAssertEqual(submenu.items[0].action.map(NSStringFromSelector), "stopCore")
        XCTAssertEqual(submenu.items[1].action.map(NSStringFromSelector), "restartCore")
        XCTAssertEqual(submenu.items[2].action.map(NSStringFromSelector), "showLogs")
    }

    func testMenuReflectsStoppedAndTransitionalStates() throws {
        let delegate = AppDelegate()
        let cases: [(CoreState, String, String, Bool)] = [
            (.stopped, "Stopped", "Start", true),
            (.starting("Preparing Core"), "Preparing", "Stop", false),
            (.starting("Preparing the Linux kernel"), "Preparing", "Stop", false),
            (.starting("Preparing the guest runtime"), "Preparing", "Stop", false),
            (.starting("Downloading Home Assistant Core"), "Downloading", "Stop", false),
            (.starting("Preparing Home Assistant Core"), "Preparing", "Stop", false),
            (.starting("Initializing Supervisor backup settings"), "Initializing", "Stop", false),
            (.starting("Starting Core"), "Starting", "Stop", false),
            (.starting("Waiting for Core to respond"), "Waiting", "Stop", false),
            (.starting("Restoring Home Assistant"), "Restoring", "Stop", false),
            (.starting("Unknown progress"), "Starting", "Stop", false),
            (.stopping, "Stopping", "Start", false)
        ]
        for (state, badge, action, enabled) in cases {
            let menu = delegate.makeMenu(state: state, launchError: nil, logsAvailable: true)
            XCTAssertFalse(menu.items[0].isEnabled)
            XCTAssertEqual(menu.items[2].badge?.stringValue, badge)
            let submenu = try XCTUnwrap(menu.items[2].submenu)
            XCTAssertEqual(submenu.items[0].title, action)
            XCTAssertEqual(submenu.items[0].isEnabled, enabled)
            XCTAssertFalse(submenu.items[1].isEnabled)
            XCTAssertTrue(submenu.items[2].isEnabled)
        }
        XCTAssertEqual(delegate.tooltip(for: .starting("Waiting for Core to respond")),
                       "Core: Waiting for Core to respond…")
    }

    func testEveryStatusBadgeIsOneWord() throws {
        let delegate = AppDelegate()
        let states: [CoreState?] = [
            .stopped, .starting("Preparing the guest runtime"), .running([]),
            .stopping, .failed("Core failed"), nil
        ]
        for state in states {
            let menu = delegate.makeMenu(state: state, launchError: nil, logsAvailable: true)
            let badge = try XCTUnwrap(menu.items[2].badge?.stringValue)
            XCTAssertEqual(badge.split(whereSeparator: \.isWhitespace).count, 1)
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
            if supervisor.state == .starting("Downloading Home Assistant Core") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(supervisor.state, .starting("Downloading Home Assistant Core"))
        let menu = try XCTUnwrap(delegate.item.menu)
        XCTAssertEqual(menu.items[2].badge?.stringValue, "Downloading")
        XCTAssertFalse(menu.items[0].isEnabled)
        try await supervisor.shutdown()
    }

    func testFailureKeepsErrorActionAndUnavailableLogsAreDisabled() throws {
        let delegate = AppDelegate()
        let failed = delegate.makeMenu(state: .failed("Core failed"), launchError: nil, logsAvailable: true)
        XCTAssertFalse(failed.items[0].isEnabled)
        XCTAssertEqual(failed.items[2].badge?.stringValue, "Failed")
        let submenu = try XCTUnwrap(failed.items[2].submenu)
        XCTAssertEqual(submenu.items.map(\.title), ["Start", "Restart", "Logs", "", "Show Error…"])
        XCTAssertTrue(submenu.items[0].isEnabled)
        XCTAssertEqual(submenu.items[4].action.map(NSStringFromSelector), "showError")

        let unavailable = delegate.makeMenu(state: nil, launchError: "Unavailable", logsAvailable: false)
        XCTAssertEqual(unavailable.items[2].badge?.stringValue, "Unavailable")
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
