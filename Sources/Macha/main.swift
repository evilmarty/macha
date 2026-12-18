import AppKit
import MachaCore

private struct ConsoleLogError: LocalizedError {
    let errorDescription: String?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let openLog: (URL, String, @escaping @MainActor @Sendable (Error?) -> Void) -> Void
    private let reportConsoleError: (Error) -> Void
    private(set) lazy var item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var supervisor: Supervisor?
    private var logs: LogStore?
    private var launchError: String?
    private var displayedError: String?
    private var badgeNeedsRelayout = false
    init(logs: LogStore? = nil,
         openLog: @escaping (URL, String, @escaping @MainActor @Sendable (Error?) -> Void) -> Void,
         reportConsoleError: @escaping (Error) -> Void) {
        self.logs = logs
        self.openLog = openLog
        self.reportConsoleError = reportConsoleError
        super.init()
    }

    override convenience init() {
        self.init(openLog: { file, identifier, completion in
            guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else {
                completion(ConsoleLogError(errorDescription: "Console.app could not be found."))
                return
            }
            NSWorkspace.shared.open([file], withApplicationAt: application,
                                    configuration: NSWorkspace.OpenConfiguration()) { _, error in
                Task { @MainActor in completion(error) }
            }
        }, reportConsoleError: { error in
            let alert = NSAlert()
            alert.messageText = "Could not open Core logs"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        })
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.image = NSImage(systemSymbolName: "house", accessibilityDescription: "macha")
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let preferences = try MachaPreferences()
            let runtime = try MachaRuntime(directory: support.appendingPathComponent("macha"), preferences: preferences)
            logs = runtime.logs
            let supervisor = Supervisor(runtime: runtime, log: runtime.supervisorLog)
            self.supervisor = supervisor
            supervisor.onChange = { [weak self] state in
                if case .failed(let message) = state { NSLog("macha: %@", message) }
                self?.updateMenu()
            }
            supervisor.onDiscoveryWarning = { message in
                NSLog("macha: %@", message)
                let alert = NSAlert()
                alert.messageText = "Network discovery unavailable"
                alert.informativeText = "\(message)\n\nCore remains available. Restart Core to retry discovery."
                alert.alertStyle = .warning
                NSApplication.shared.activate(ignoringOtherApps: true)
                alert.runModal()
            }
            supervisor.onActionError = { message in
                let alert = NSAlert()
                alert.messageText = "Core could not be controlled"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.runModal()
            }
            updateMenu()
            if preferences.startCoreAutomatically { supervisor.start() }
        } catch {
            launchError = error.localizedDescription
            NSLog("macha: %@", error.localizedDescription)
            updateMenu()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let supervisor else { return .terminateNow }
        Task {
            do {
                try await supervisor.shutdown()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Core could not be stopped cleanly"
                if error is SupervisorLifecycleError {
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
                alert.informativeText = "\(error.localizedDescription)\n\nQuit anyway?"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Quit Anyway")
                alert.addButton(withTitle: "Cancel")
                sender.reply(toApplicationShouldTerminate: alert.runModal() == .alertFirstButtonReturn)
            }
        }
        return .terminateLater
    }

    private func updateMenu() {
        updateMenu(state: supervisor?.state, launchError: launchError, logsAvailable: coreLogAvailable)
    }

    private var coreLogAvailable: Bool {
        guard let url = logs?.coreLogURL else { return false }
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        return files.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && files.isReadableFile(atPath: url.path)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === item.menu?.items[2].submenu else { return }
        menu.items[2].isEnabled = coreLogAvailable
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === item.menu { badgeNeedsRelayout = false }
    }

    func menu(_ menu: NSMenu, willHighlight highlightedItem: NSMenuItem?) {
        guard menu === item.menu, badgeNeedsRelayout, highlightedItem !== menu.items[2] else { return }
        DispatchQueue.main.async { [weak self, weak menu] in
            guard let self, let menu, menu === self.item.menu else { return }
            self.relayoutBadge(in: menu)
        }
    }

    private func relayoutBadge(in menu: NSMenu) {
        guard badgeNeedsRelayout, menu.highlightedItem !== menu.items[2] else { return }
        badgeNeedsRelayout = false
        let core = menu.items[2]
        // AppKit doesn't resize an existing badge while its menu is tracking.
        menu.removeItem(at: 2)
        menu.insertItem(core, at: 2)
    }

    func updateMenu(state: CoreState?, launchError: String?, logsAvailable: Bool) {
        if let menu = item.menu {
            updateMenu(menu, state: state, launchError: launchError, logsAvailable: logsAvailable)
        } else {
            item.menu = makeMenu(state: state, launchError: launchError, logsAvailable: logsAvailable)
        }
        item.button?.toolTip = tooltip(for: state)
    }

    func tooltip(for state: CoreState?) -> String {
        if case .starting(let detail) = state {
            return "Core: \(detail)…"
        }
        return "Core: \(status(for: state))"
    }

    private func status(for state: CoreState?) -> String {
        switch state {
        case .stopped: return "Stopped"
        case .starting(let detail):
            let phase = detail.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            return ["Preparing", "Downloading", "Initializing", "Waiting", "Restoring"].contains(phase)
                ? phase : "Starting"
        case .running: return "Running"
        case .stopping: return "Stopping"
        case .failed: return "Failed"
        case nil: return "Unavailable"
        }
    }

    func makeMenu(state: CoreState?, launchError: String?, logsAvailable: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(command("Open in browser", #selector(openAddress(_:))))
        menu.addItem(.separator())

        let core = NSMenuItem(title: "Core", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Core")
        submenu.autoenablesItems = false
        submenu.delegate = self
        submenu.addItem(command("Start", #selector(startCore)))
        submenu.addItem(command("Restart", #selector(restartCore)))
        submenu.addItem(command("Logs", #selector(showLogs)))
        core.submenu = submenu
        menu.addItem(core)
        menu.addItem(.separator())
        menu.addItem(command("Quit", #selector(quit), key: "q"))
        updateMenu(menu, state: state, launchError: launchError, logsAvailable: logsAvailable)
        return menu
    }

    private func updateMenu(_ menu: NSMenu, state: CoreState?, launchError: String?, logsAvailable: Bool) {
        let open = menu.items[0]
        if case .running(let addresses) = state, let address = addresses.first,
           let url = URL(string: address), url.scheme == "http", url.host != nil {
            open.representedObject = address
            open.isEnabled = true
        } else {
            open.representedObject = nil
            open.isEnabled = false
        }

        let core = menu.items[2]
        let badge = status(for: state)
        if core.badge?.stringValue != badge {
            core.badge = NSMenuItemBadge(string: badge)
            badgeNeedsRelayout = true
            relayoutBadge(in: menu)
        }
        let submenu = core.submenu!
        let startStop = submenu.items[0]
        switch state {
        case .running:
            startStop.title = "Stop"
            startStop.action = #selector(stopCore)
            startStop.isEnabled = true
        case .starting:
            startStop.title = "Stop"
            startStop.action = #selector(stopCore)
            startStop.isEnabled = false
        case .stopped, .failed:
            startStop.title = "Start"
            startStop.action = #selector(startCore)
            startStop.isEnabled = true
        case .stopping, nil:
            startStop.title = "Start"
            startStop.action = #selector(startCore)
            startStop.isEnabled = false
        }
        submenu.items[1].isEnabled = if case .running = state { true } else { false }
        submenu.items[2].isEnabled = logsAvailable

        if case .failed(let detail) = state {
            displayedError = detail
        } else if let launchError {
            displayedError = launchError
        } else {
            displayedError = nil
        }
        if displayedError != nil, submenu.items.count == 3 {
            submenu.addItem(.separator())
            submenu.addItem(command("Show Error…", #selector(showError)))
        } else if displayedError == nil, submenu.items.count > 3 {
            submenu.removeItem(at: 4)
            submenu.removeItem(at: 3)
        }
    }

    private func command(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func startCore() { supervisor?.start() }
    @objc private func stopCore() { supervisor?.stop() }
    @objc private func restartCore() { supervisor?.restart() }
    @objc private func quit() { NSApplication.shared.terminate(self) }

    @objc private func showError() {
        guard let displayedError else { return }
        let alert = NSAlert()
        alert.messageText = "macha could not run Core"
        alert.informativeText = displayedError
        alert.alertStyle = .warning
        alert.runModal()
    }

    @objc private func openAddress(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let url = URL(string: value),
              NSWorkspace.shared.open(url) else {
            let alert = NSAlert()
            alert.messageText = "Could not open Home Assistant"
            alert.informativeText = "Check your default browser and try again."
            alert.alertStyle = .warning
            alert.runModal()
            return
        }
    }

    @objc private func showLogs() {
        guard coreLogAvailable, let url = logs?.coreLogURL else {
            reportConsoleError(ConsoleLogError(errorDescription: "The Core log file is no longer available."))
            return
        }
        openLog(url, "com.apple.Console") { [weak self] error in
            if let error { self?.reportConsoleError(error) }
        }
    }
}

@main
struct Macha {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
