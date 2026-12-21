import AppKit
import MachaCore
import QuartzCore

private struct ConsoleLogError: LocalizedError {
    let errorDescription: String?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let openLog: (URL, String, @escaping @MainActor @Sendable (Error?) -> Void) -> Void
    private let reportConsoleError: (Error) -> Void
    private let openURL: (URL) -> Bool
    private(set) lazy var item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var supervisor: Supervisor?
    private var runtime: MachaRuntime?
    private var dataDirectory: URL?
    private let defaults: UserDefaults
    private(set) var preferencesWindowController: PreferencesWindowController?
    private var wifiLocationPermission: WiFiLocationPermissionController?
    private let bluetoothPermission = BluetoothPermissionController()
    private let microphonePermission = MicrophonePermissionController()
    private var logs: LogStore?
    private var launchError: String?
    private var displayedError: String?
    private var isCheckingForMachaUpdate = false
    private var isUpdatingMacha = false
    private var machaUpdateCheckTask: Task<Void, Never>?
    private(set) var displayedStatusBarIcon: StatusBarIcon?
    private(set) var isStatusBarIconPulsing = false
    static let pulseAnimationKey = "macha.statusBarIcon.pulse"
    init(logs: LogStore? = nil,
         defaults: UserDefaults = .standard,
         dataDirectory: URL? = nil,
         openLog: @escaping (URL, String, @escaping @MainActor @Sendable (Error?) -> Void) -> Void,
         reportConsoleError: @escaping (Error) -> Void,
         openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.logs = logs
        self.defaults = defaults
        self.dataDirectory = dataDirectory
        self.openLog = openLog
        self.reportConsoleError = reportConsoleError
        self.openURL = openURL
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
            alert.messageText = "Could not open logs"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        })
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        updateStatusBarIcon(state: nil, installedApps: [], activeProgress: [])
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let directory = support.appendingPathComponent("macha")
            dataDirectory = directory
            let preferences = try MachaPreferences(defaults: defaults)
            let runtime = try MachaRuntime(directory: directory, preferences: preferences)
            self.runtime = runtime
            logs = runtime.logs
            let supervisor = Supervisor(runtime: runtime, log: runtime.supervisorLog)
            self.supervisor = supervisor
            supervisor.onChange = { [weak self] state in
                if case .failed(let message) = state { UnifiedLogging.supervisor.error("\(message, privacy: .public)") }
                self?.updateMenu()
                self?.preferencesWindowController?.updateRuntimeState(
                    coreState: state, installedApps: self?.supervisor?.installedApps ?? []
                )
            }
            supervisor.onAppsChange = { [weak self] apps in
                self?.updateMenu()
                self?.preferencesWindowController?.updateRuntimeState(
                    coreState: self?.supervisor?.state, installedApps: apps
                )
            }
            supervisor.onCoreUpdateChange = { [weak self] _ in
                self?.updateMenu()
            }
            supervisor.onMachaUpdateChange = { [weak self] _ in
                self?.updateMenu()
            }
            supervisor.onCoreRestartRequiredChange = { [weak self] _ in
                self?.updateMenu()
            }
            supervisor.onCoreBackupActivityChange = { [weak self] _ in
                self?.updateMenu()
            }
            supervisor.onProgressChange = { [weak self] _ in
                self?.updateMenu()
            }
            supervisor.onBluetoothProxyStatusChange = { [weak self] status in
                self?.preferencesWindowController?.updateBluetoothProxyStatus(status)
            }
            supervisor.onDiscoveryWarning = { message in
                UnifiedLogging.supervisor.warning("\(message, privacy: .public)")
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
            supervisor.onAppActionError = { message in
                let alert = NSAlert()
                alert.messageText = "App could not be controlled"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.runModal()
            }
            updateMenu()
            supervisor.refreshInstalledApps()
            startPeriodicMachaUpdateChecks()
            if preferences.startCoreAutomatically { supervisor.start() }
        } catch {
            launchError = error.localizedDescription
            UnifiedLogging.supervisor.error("\(error.localizedDescription, privacy: .public)")
            updateMenu()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        preferencesWindowController?.updateBluetoothPermissionStatus(bluetoothPermission.status)
        preferencesWindowController?.updateMicrophonePermissionStatus(microphonePermission.status)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let supervisor else { return .terminateNow }
        Task {
            do {
                try await supervisor.shutdown()
                machaUpdateCheckTask?.cancel()
                machaUpdateCheckTask = nil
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
                let shouldQuit = alert.runModal() == .alertFirstButtonReturn
                if shouldQuit {
                    machaUpdateCheckTask?.cancel()
                    machaUpdateCheckTask = nil
                }
                sender.reply(toApplicationShouldTerminate: shouldQuit)
            }
        }
        return .terminateLater
    }

    private func startPeriodicMachaUpdateChecks() {
        machaUpdateCheckTask?.cancel()
        machaUpdateCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                guard let self, let supervisor = self.supervisor else { return }
                if !self.isCheckingForMachaUpdate && !self.isUpdatingMacha {
                    _ = try? await supervisor.checkForMachaUpdate()
                }
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }

    private func updateMenu() {
        updateMenu(state: supervisor?.state, launchError: launchError,
                   logsAvailable: coreLogAvailable, installedApps: supervisor?.installedApps ?? [],
                   coreUpdateAvailable: supervisor?.coreUpdateVersion != nil,
                   coreRestartRequired: supervisor?.coreRestartRequired ?? false,
                   coreBackupActivity: supervisor?.coreBackupActivity,
                   activeProgress: supervisor?.activeProgress ?? [],
                   machaUpdateRelease: supervisor?.machaUpdateRelease,
                   isCheckingForMachaUpdate: isCheckingForMachaUpdate,
                   isUpdatingMacha: isUpdatingMacha)
    }

    private var coreLogAvailable: Bool {
        logFileAvailable(at: logs?.coreLogURL)
    }

    private var supervisorLogAvailable: Bool {
        logFileAvailable(at: logs?.supervisorLogURL)
    }

    private func appLogAvailable(for slug: String) -> Bool {
        logFileAvailable(at: logs?.appLogURL(for: slug))
    }

    private func logFileAvailable(at url: URL?) -> Bool {
        guard let url else { return false }
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        return files.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && files.isReadableFile(atPath: url.path)
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === item.menu {
            supervisor?.refreshInstalledApps()
            if let logsItem = menu.items.first(where: { $0.action == #selector(showSupervisorLogs) }) {
                logsItem.isEnabled = supervisorLogAvailable
            }
        } else if let logsItem = menu.items.first(where: { $0.action == #selector(showLogs) }) {
            logsItem.isEnabled = coreLogAvailable
        } else if let appItem = item.menu?.items.first(where: { $0.submenu === menu }),
                  let slug = appItem.representedObject as? String,
                  let logsItem = menu.items.first(where: { $0.action == #selector(showAppLogs(_:)) }) {
            logsItem.isEnabled = appLogAvailable(for: slug)
        }
    }

    func updateMenu(state: CoreState?, launchError: String?, logsAvailable: Bool,
                    installedApps: [InstalledApp] = [], coreUpdateAvailable: Bool = false,
                    coreRestartRequired: Bool = false,
                    coreBackupActivity: CoreBackupActivity? = nil,
                    activeProgress: [Double] = [],
                    machaUpdateRelease: MachaReleaseInfo? = nil,
                    isCheckingForMachaUpdate: Bool = false,
                    isUpdatingMacha: Bool = false) {
        if let menu = item.menu {
            updateMenu(menu, state: state, launchError: launchError,
                       logsAvailable: logsAvailable, installedApps: installedApps,
                       coreUpdateAvailable: coreUpdateAvailable,
                       coreRestartRequired: coreRestartRequired,
                       coreBackupActivity: coreBackupActivity,
                       machaUpdateRelease: machaUpdateRelease,
                       isCheckingForMachaUpdate: isCheckingForMachaUpdate,
                       isUpdatingMacha: isUpdatingMacha)
        } else {
            item.menu = makeMenu(state: state, launchError: launchError,
                                 logsAvailable: logsAvailable, installedApps: installedApps,
                                 coreUpdateAvailable: coreUpdateAvailable,
                                 coreRestartRequired: coreRestartRequired,
                                 coreBackupActivity: coreBackupActivity,
                                 machaUpdateRelease: machaUpdateRelease,
                                 isCheckingForMachaUpdate: isCheckingForMachaUpdate,
                                 isUpdatingMacha: isUpdatingMacha)
        }
        item.button?.toolTip = tooltip(for: state, backupActivity: coreBackupActivity)
        updateStatusBarIcon(state: state, installedApps: installedApps,
                            coreBackupActivity: coreBackupActivity, activeProgress: activeProgress)
    }

    func aggregatedProgress(for state: CoreState?,
                            installedApps: [InstalledApp] = [],
                            activeProgress: [Double] = []) -> Double? {
        var values: [Double] = []
        if case .downloading(_, let progress) = state, progress.isFinite {
            values.append(min(max(progress, 0), 1))
        }
        for app in installedApps {
            if let progress = app.progress, progress.isFinite {
                values.append(min(max(progress, 0), 1))
            }
        }
        for progress in activeProgress where progress.isFinite {
            values.append(min(max(progress, 0), 1))
        }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    func statusBarIcon(for state: CoreState?,
                       installedApps: [InstalledApp] = [],
                       activeProgress: [Double] = []) -> StatusBarIcon {
        if let progress = aggregatedProgress(for: state, installedApps: installedApps,
                                             activeProgress: activeProgress) {
            return .progress(progress)
        }
        if case .running = state {
            return .coreRunning
        }
        return .coreStopped
    }

    func shouldPulseStatusBarIcon(for state: CoreState?,
                                  installedApps: [InstalledApp] = [],
                                  coreBackupActivity: CoreBackupActivity? = nil,
                                  activeProgress: [Double] = []) -> Bool {
        guard aggregatedProgress(for: state, installedApps: installedApps,
                                 activeProgress: activeProgress) == nil else {
            return false
        }
        if effectiveBackupActivity(for: state, backupActivity: coreBackupActivity) != nil {
            return true
        }
        switch state {
        case .starting, .stopping:
            return true
        case .stopped, .downloading, .running, .failed, nil:
            return false
        }
    }

    private func updateStatusBarIcon(state: CoreState?,
                                     installedApps: [InstalledApp],
                                     coreBackupActivity: CoreBackupActivity? = nil,
                                     activeProgress: [Double]) {
        let resolved = statusBarIcon(for: state, installedApps: installedApps,
                                     activeProgress: activeProgress)
        if resolved != displayedStatusBarIcon || item.button?.image == nil {
            displayedStatusBarIcon = resolved
            item.button?.image = resolved.image
        }
        updateStatusBarIconPulse(shouldPulseStatusBarIcon(for: state,
                                                          installedApps: installedApps,
                                                          coreBackupActivity: coreBackupActivity,
                                                          activeProgress: activeProgress))
    }

    private func updateStatusBarIconPulse(_ pulsing: Bool) {
        guard let button = item.button else {
            isStatusBarIconPulsing = false
            return
        }
        if pulsing == isStatusBarIconPulsing {
            if !pulsing || button.layer?.animation(forKey: Self.pulseAnimationKey) != nil {
                return
            }
        }
        isStatusBarIconPulsing = pulsing
        if pulsing {
            button.wantsLayer = true
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 1.0
            animation.toValue = 0.25
            animation.duration = 0.8
            animation.autoreverses = true
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animation.isRemovedOnCompletion = false
            button.layer?.add(animation, forKey: Self.pulseAnimationKey)
        } else {
            button.layer?.removeAnimation(forKey: Self.pulseAnimationKey)
        }
    }

    private func effectiveBackupActivity(for state: CoreState?,
                                         backupActivity: CoreBackupActivity?) -> CoreBackupActivity? {
        switch state {
        case .stopped, .failed, nil:
            return nil
        case .starting, .downloading, .running, .stopping:
            break
        }
        if let backupActivity {
            switch backupActivity {
            case .backingUp(let progress):
                let normalized = progress.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
                return .backingUp(normalized)
            case .restoring(let progress):
                let normalized = progress.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
                return .restoring(normalized)
            }
        }
        if case .starting(let detail) = state {
            if detail.hasPrefix("Backing up") { return .backingUp(nil) }
            if detail.hasPrefix("Restoring") { return .restoring(nil) }
        }
        return nil
    }

    private func backupStatusTitle(for activity: CoreBackupActivity) -> String {
        switch activity {
        case .backingUp(let progress):
            if let progress {
                return "Backing up… \(Int((progress * 100).rounded()))%"
            }
            return "Backing up…"
        case .restoring(let progress):
            if let progress {
                return "Restoring… \(Int((progress * 100).rounded()))%"
            }
            return "Restoring…"
        }
    }

    func tooltip(for state: CoreState?, backupActivity: CoreBackupActivity? = nil) -> String {
        if let activity = effectiveBackupActivity(for: state, backupActivity: backupActivity) {
            return "Core: \(backupStatusTitle(for: activity))"
        }
        if case .starting(let detail) = state {
            return "Core: \(detail)…"
        }
        if case .downloading(let detail, let progress) = state {
            return "Core: \(detail)… \(Int((progress * 100).rounded()))%"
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
        case .downloading: return "Downloading"
        case .running: return "Running"
        case .stopping: return "Stopping"
        case .failed: return "Failed"
        case nil: return "Unavailable"
        }
    }

    func indicator(for state: CoreState?, launchError: String? = nil,
                   updateAvailable: Bool = false, restartRequired: Bool = false,
                   backupActivity: CoreBackupActivity? = nil) -> CoreStatusIndicator {
        if launchError != nil {
            return .failed
        }
        if let activity = effectiveBackupActivity(for: state, backupActivity: backupActivity) {
            switch activity {
            case .backingUp(let progress): return .backingUp(progress)
            case .restoring(let progress): return .restoring(progress)
            }
        }
        switch state {
        case .running: return (updateAvailable || restartRequired) ? .attention : .running
        case .stopped, nil: return .stopped
        case .failed: return .failed
        case .starting(let detail):
            let phase = detail.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            if phase == "Preparing" { return .preparing }
            return .starting
        case .downloading(_, let progress): return .downloading(progress)
        case .stopping: return .starting
        }
    }

    func indicator(for state: InstalledApp.State) -> CoreStatusIndicator {
        switch state {
        case .running: return .running
        case .starting, .stopping: return .starting
        case .stopped: return .stopped
        case .interrupted: return .failed
        }
    }

    func indicator(for app: InstalledApp) -> CoreStatusIndicator {
        if let progress = app.progress, progress.isFinite {
            return .downloading(min(max(progress, 0), 1))
        }
        if app.updateAvailable {
            switch app.state {
            case .running, .stopped: return .attention
            case .starting, .stopping: return .starting
            case .interrupted: return .failed
            }
        }
        if app.restartRequired, app.state == .running {
            return .attention
        }
        return indicator(for: app.state)
    }

    func makeMenu(state: CoreState?, launchError: String?, logsAvailable: Bool,
                  installedApps: [InstalledApp] = [], coreUpdateAvailable: Bool = false,
                  coreRestartRequired: Bool = false,
                  coreBackupActivity: CoreBackupActivity? = nil,
                  machaUpdateRelease: MachaReleaseInfo? = nil,
                  isCheckingForMachaUpdate: Bool = false,
                  isUpdatingMacha: Bool = false) -> NSMenu {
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
        submenu.addItem(.separator())
        submenu.addItem(command("Logs", #selector(showLogs)))
        core.submenu = submenu
        menu.addItem(core)

        menu.addItem(.separator())
        menu.addItem(command("Logs", #selector(showSupervisorLogs)))
        menu.addItem(command("Preferences…", #selector(openPreferences)))
        menu.addItem(command("Check for Updates…", #selector(checkForMachaUpdates)))
        menu.addItem(.separator())
        menu.addItem(command("Quit", #selector(quit)))
        updateMenu(menu, state: state, launchError: launchError,
                   logsAvailable: logsAvailable, installedApps: installedApps,
                   coreUpdateAvailable: coreUpdateAvailable,
                   coreRestartRequired: coreRestartRequired,
                   coreBackupActivity: coreBackupActivity,
                   machaUpdateRelease: machaUpdateRelease,
                   isCheckingForMachaUpdate: isCheckingForMachaUpdate,
                   isUpdatingMacha: isUpdatingMacha)
        return menu
    }

    private static let restartRequiredTag = 1001
    private static let backupStatusTag = 1002

    private func makeRestartRequiredItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Restart required", action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.tag = Self.restartRequiredTag
        return item
    }

    private func makeBackupStatusItem(title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.tag = Self.backupStatusTag
        return item
    }

    private func updateMenu(_ menu: NSMenu, state: CoreState?, launchError: String?, logsAvailable: Bool,
                            installedApps: [InstalledApp], coreUpdateAvailable: Bool,
                            coreRestartRequired: Bool,
                            coreBackupActivity: CoreBackupActivity? = nil,
                            machaUpdateRelease: MachaReleaseInfo? = nil,
                            isCheckingForMachaUpdate: Bool = false,
                            isUpdatingMacha: Bool = false) {
        let open = menu.items[0]
        let coreAddress: String?
        if case .running(let addresses) = state, let address = addresses.first,
           let url = URL(string: address), url.scheme == "http", url.host != nil {
            open.representedObject = address
            open.isEnabled = true
            coreAddress = address
        } else {
            open.representedObject = nil
            open.isEnabled = false
            coreAddress = nil
        }

        let coreRunning: Bool = if case .running = state { true } else { false }
        let backupActivity = effectiveBackupActivity(for: state, backupActivity: coreBackupActivity)
        let isBackupOrRestoreActive = backupActivity != nil
        let core = menu.items[2]
        core.badge = nil
        core.image = indicator(for: state, launchError: launchError,
                               updateAvailable: coreUpdateAvailable,
                               restartRequired: coreRestartRequired,
                               backupActivity: coreBackupActivity).image
        let submenu = core.submenu!

        if let existingBackupIndex = submenu.items.firstIndex(where: { $0.tag == Self.backupStatusTag }) {
            if let backupActivity {
                submenu.items[existingBackupIndex].title = backupStatusTitle(for: backupActivity)
            } else {
                if existingBackupIndex + 1 < submenu.items.count,
                   submenu.items[existingBackupIndex + 1].isSeparatorItem {
                    submenu.removeItem(at: existingBackupIndex + 1)
                }
                submenu.removeItem(at: existingBackupIndex)
            }
        } else if let backupActivity {
            submenu.insertItem(makeBackupStatusItem(title: backupStatusTitle(for: backupActivity)), at: 0)
            submenu.insertItem(.separator(), at: 1)
        }

        let backupOffset = isBackupOrRestoreActive ? 2 : 0
        let showCoreRestartNotice = coreRestartRequired && coreRunning
        if let existingRestartIndex = submenu.items.firstIndex(where: { $0.tag == Self.restartRequiredTag }) {
            if !showCoreRestartNotice {
                if existingRestartIndex + 1 < submenu.items.count,
                   submenu.items[existingRestartIndex + 1].isSeparatorItem {
                    submenu.removeItem(at: existingRestartIndex + 1)
                }
                submenu.removeItem(at: existingRestartIndex)
            }
        } else if showCoreRestartNotice {
            submenu.insertItem(makeRestartRequiredItem(), at: backupOffset)
            submenu.insertItem(.separator(), at: backupOffset + 1)
        }

        let updateInsertIndex = backupOffset + (showCoreRestartNotice ? 2 : 0)
        if let existingUpdateIndex = submenu.items.firstIndex(where: { $0.action == #selector(updateCore) }) {
            if coreUpdateAvailable {
                submenu.items[existingUpdateIndex].isEnabled = coreRunning && !isBackupOrRestoreActive
            } else {
                if existingUpdateIndex + 1 < submenu.items.count,
                   submenu.items[existingUpdateIndex + 1].isSeparatorItem {
                    submenu.removeItem(at: existingUpdateIndex + 1)
                }
                submenu.removeItem(at: existingUpdateIndex)
            }
        } else if coreUpdateAvailable {
            let updateItem = command("Update", #selector(updateCore))
            updateItem.isEnabled = coreRunning && !isBackupOrRestoreActive
            submenu.insertItem(updateItem, at: updateInsertIndex)
            submenu.insertItem(.separator(), at: updateInsertIndex + 1)
        }

        let controlOffset = updateInsertIndex + (coreUpdateAvailable ? 2 : 0)
        let startStop = submenu.items[controlOffset]
        switch state {
        case .running:
            startStop.title = "Stop"
            startStop.action = #selector(stopCore)
            startStop.isEnabled = !isBackupOrRestoreActive
        case .starting, .downloading:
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
        submenu.items[controlOffset + 1].isEnabled = coreRunning && !isBackupOrRestoreActive

        submenu.items.first(where: { $0.action == #selector(showLogs) })?.isEnabled = logsAvailable

        if case .failed(let detail) = state {
            displayedError = detail
        } else if let launchError {
            displayedError = launchError
        } else {
            displayedError = nil
        }
        let errorIndex = submenu.items.firstIndex(where: { $0.action == #selector(showError) })
        if displayedError != nil, errorIndex == nil {
            submenu.addItem(.separator())
            submenu.addItem(command("Show Error…", #selector(showError)))
        } else if displayedError == nil, let errorIndex {
            submenu.removeItem(at: errorIndex)
            if errorIndex > 0, submenu.items[errorIndex - 1].isSeparatorItem {
                submenu.removeItem(at: errorIndex - 1)
            }
        }

        updateAppItems(in: menu, installedApps: installedApps,
                       coreAddress: coreAddress, coreRunning: coreRunning)
        menu.items.first(where: { $0.action == #selector(showSupervisorLogs) })?.isEnabled = supervisorLogAvailable
        if let updateItem = menu.items.first(where: { $0.action == #selector(checkForMachaUpdates) }) {
            if isUpdatingMacha {
                updateItem.title = "Updating macHA…"
                updateItem.isEnabled = false
            } else if isCheckingForMachaUpdate {
                updateItem.title = "Checking for Updates…"
                updateItem.isEnabled = false
            } else if let release = machaUpdateRelease {
                updateItem.title = "Update macHA (\(release.version))…"
                updateItem.isEnabled = true
            } else {
                updateItem.title = "Check for Updates…"
                updateItem.isEnabled = true
            }
        }
    }

    private func updateAppItems(in menu: NSMenu, installedApps: [InstalledApp],
                                coreAddress: String?, coreRunning: Bool) {
        let sorted = installedApps.sorted { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return order == .orderedSame ? lhs.slug < rhs.slug : order == .orderedAscending
        }
        let appStart = 3
        let trailingCount = 6
        let appCount = max(0, menu.items.count - appStart - trailingCount)
        let existingItems = Array(menu.items[appStart..<(appStart + appCount)])
        let existingSlugs = existingItems.compactMap { $0.representedObject as? String }

        if existingSlugs == sorted.map(\.slug), existingItems.count == sorted.count {
            for (index, app) in sorted.enumerated() {
                updateAppItem(existingItems[index], app: app, coreAddress: coreAddress, coreRunning: coreRunning)
            }
            return
        }

        for _ in 0..<appCount {
            menu.removeItem(at: appStart)
        }
        for (index, app) in sorted.enumerated() {
            let item = NSMenuItem(title: app.name, action: nil, keyEquivalent: "")
            item.representedObject = app.slug
            let appSubmenu = NSMenu(title: app.name)
            appSubmenu.autoenablesItems = false
            appSubmenu.delegate = self
            item.submenu = appSubmenu
            updateAppItem(item, app: app, coreAddress: coreAddress, coreRunning: coreRunning)
            menu.insertItem(item, at: appStart + index)
        }
    }

    private func updateAppItem(_ item: NSMenuItem, app: InstalledApp,
                               coreAddress: String?, coreRunning: Bool) {
        item.title = app.name
        item.image = indicator(for: app).image
        item.toolTip = nil
        item.isEnabled = true

        guard let submenu = item.submenu else { return }
        let exposesUI = app.hasIngress || app.webUI != nil
        let hasUpdate = app.updateAvailable
        let showRestartNotice = app.restartRequired && app.state == .running
        let expectedCount = 4 + (showRestartNotice ? 2 : 0) + (exposesUI ? 2 : 0) + (hasUpdate ? 2 : 0)
        let currentlyHasUpdate = submenu.items.contains(where: { $0.action == #selector(updateApp(_:)) })
        let currentlyHasRestartNotice = submenu.items.contains(where: { $0.tag == Self.restartRequiredTag })
        if submenu.items.count != expectedCount
            || currentlyHasUpdate != hasUpdate
            || currentlyHasRestartNotice != showRestartNotice {
            submenu.removeAllItems()
            if showRestartNotice {
                submenu.addItem(makeRestartRequiredItem())
                submenu.addItem(.separator())
            }
            if hasUpdate {
                submenu.addItem(command("Update", #selector(updateApp(_:))))
                submenu.addItem(.separator())
            }
            if exposesUI {
                submenu.addItem(command("Open in browser", #selector(openAppUI(_:))))
                submenu.addItem(.separator())
            }
            submenu.addItem(command("Start", #selector(startApp(_:))))
            submenu.addItem(command("Restart", #selector(restartApp(_:))))
            submenu.addItem(.separator())
            submenu.addItem(command("Logs", #selector(showAppLogs(_:))))
        }

        var offset = 0
        if showRestartNotice {
            offset += 2
        }
        if hasUpdate {
            let updateItem = submenu.items[offset]
            updateItem.representedObject = app.slug
            updateItem.isEnabled = coreRunning && app.state != .starting && app.state != .stopping
            offset += 2
        }
        if exposesUI {
            let open = submenu.items[offset]
            if let url = app.uiURL(coreAddress: coreAddress) {
                open.representedObject = url.absoluteString
                open.isEnabled = true
            } else {
                open.representedObject = nil
                open.isEnabled = false
            }
            offset += 2
        }

        let startStop = submenu.items[offset]
        startStop.representedObject = app.slug
        switch app.state {
        case .running:
            startStop.title = "Stop"
            startStop.action = #selector(stopApp(_:))
            startStop.isEnabled = coreRunning
        case .starting:
            startStop.title = "Stop"
            startStop.action = #selector(stopApp(_:))
            startStop.isEnabled = false
        case .stopped, .interrupted:
            startStop.title = "Start"
            startStop.action = #selector(startApp(_:))
            startStop.isEnabled = coreRunning
        case .stopping:
            startStop.title = "Start"
            startStop.action = #selector(startApp(_:))
            startStop.isEnabled = false
        }

        let restart = submenu.items[offset + 1]
        restart.representedObject = app.slug
        restart.isEnabled = coreRunning && app.state == .running

        let logsItem = submenu.items[offset + 3]
        logsItem.representedObject = app.slug
        logsItem.isEnabled = appLogAvailable(for: app.slug)
    }

    enum StatusBarIcon: Equatable {
        case coreStopped
        case coreRunning
        case progress(Double)

        var image: NSImage? {
            switch self {
            case .coreStopped:
                let image = NSImage(systemSymbolName: "house", accessibilityDescription: "macHA")
                image?.isTemplate = true
                return image
            case .coreRunning:
                let image = NSImage(systemSymbolName: "house.fill", accessibilityDescription: "macHA")
                image?.isTemplate = true
                return image
            case .progress(let progress):
                let clamped = min(max(progress, 0), 1)
                let percent = Int((clamped * 100).rounded())
                let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
                    let center = NSPoint(x: bounds.midX, y: bounds.midY)
                    let outline = NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2))
                    outline.lineWidth = 1.5
                    NSColor.black.setStroke()
                    outline.stroke()

                    if clamped > 0 {
                        let radius: CGFloat = 5
                        let fill = NSBezierPath()
                        if clamped >= 1 {
                            fill.appendOval(in: bounds.insetBy(dx: 4, dy: 4))
                        } else {
                            fill.move(to: center)
                            fill.appendArc(withCenter: center, radius: radius, startAngle: 90,
                                           endAngle: 90 - 360 * clamped, clockwise: true)
                            fill.close()
                        }
                        NSColor.black.setFill()
                        fill.fill()
                    }
                    return true
                }
                image.isTemplate = true
                image.accessibilityDescription = "macHA — \(percent)%"
                return image
            }
        }
    }

    enum CoreStatusIndicator: Equatable {
        case running
        case attention
        case stopped
        case failed
        case starting
        case preparing
        case downloading(Double)
        case backingUp(Double?)
        case restoring(Double?)

        private static func drawRadialProgress(in bounds: NSRect, progress: Double, color: NSColor) {
            let center = NSPoint(x: bounds.midX, y: bounds.midY)
            let outline = NSBezierPath(ovalIn: bounds.insetBy(dx: 2.5, dy: 2.5))
            outline.lineWidth = 1
            color.setStroke()
            outline.stroke()

            let clamped = min(max(progress, 0), 1)
            if clamped > 0 {
                let radius: CGFloat = 3.5
                let fill = NSBezierPath()
                if clamped == 1 {
                    fill.appendOval(in: bounds.insetBy(dx: 4.5, dy: 4.5))
                } else {
                    fill.move(to: center)
                    fill.appendArc(withCenter: center, radius: radius, startAngle: 90,
                                   endAngle: 90 - 360 * clamped, clockwise: true)
                    fill.close()
                }
                color.setFill()
                fill.fill()
            }
        }

        var image: NSImage {
            let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { bounds in
                switch self {
                case .running:
                    NSColor.systemGreen.setFill()
                    NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).fill()
                case .attention:
                    NSColor.systemYellow.setFill()
                    NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).fill()
                case .stopped, .preparing:
                    NSColor.systemGray.setFill()
                    NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).fill()
                case .failed:
                    NSColor.systemRed.setFill()
                    NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).fill()
                case .starting:
                    NSColor.systemBlue.setFill()
                    NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).fill()
                case .downloading(let progress):
                    Self.drawRadialProgress(in: bounds, progress: progress, color: .secondaryLabelColor)
                case .backingUp(let progress):
                    if let progress, progress.isFinite {
                        Self.drawRadialProgress(in: bounds, progress: progress, color: .systemBlue)
                    } else {
                        NSColor.systemBlue.setFill()
                        NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).fill()
                    }
                case .restoring(let progress):
                    if let progress, progress.isFinite {
                        Self.drawRadialProgress(in: bounds, progress: progress, color: .systemOrange)
                    } else {
                        NSColor.systemOrange.setFill()
                        NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).fill()
                    }
                }
                return true
            }
            image.isTemplate = false
            return image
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
    @objc private func updateCore() { supervisor?.updateCore() }
    @objc private func startApp(_ sender: NSMenuItem) {
        guard let slug = sender.representedObject as? String else { return }
        supervisor?.startApp(slug)
    }
    @objc private func stopApp(_ sender: NSMenuItem) {
        guard let slug = sender.representedObject as? String else { return }
        supervisor?.stopApp(slug)
    }
    @objc private func restartApp(_ sender: NSMenuItem) {
        guard let slug = sender.representedObject as? String else { return }
        supervisor?.restartApp(slug)
    }
    @objc private func updateApp(_ sender: NSMenuItem) {
        guard let slug = sender.representedObject as? String else { return }
        supervisor?.updateApp(slug)
    }
    @objc private func quit() { NSApplication.shared.terminate(self) }

    @objc func checkForMachaUpdates() {
        guard !isCheckingForMachaUpdate, !isUpdatingMacha, let supervisor else { return }
        if let release = supervisor.machaUpdateRelease {
            presentMachaUpdateAvailableAlert(currentVersion: MachaVersion.currentAppVersion(), release: release)
            return
        }
        isCheckingForMachaUpdate = true
        updateMenu()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await supervisor.checkForMachaUpdate()
                self.isCheckingForMachaUpdate = false
                self.updateMenu()
                if result.updateAvailable, let latest = result.latestRelease {
                    self.presentMachaUpdateAvailableAlert(
                        currentVersion: result.currentVersion,
                        release: latest
                    )
                } else {
                    let alert = NSAlert()
                    alert.messageText = "macHA is up to date"
                    alert.informativeText = "macHA \(result.currentVersion) is currently the newest version available."
                    alert.alertStyle = .informational
                    alert.addButton(withTitle: "OK")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
            } catch {
                self.isCheckingForMachaUpdate = false
                self.updateMenu()
                let alert = NSAlert()
                alert.messageText = "Could not check for updates"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                NSApplication.shared.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    private func presentMachaUpdateAvailableAlert(currentVersion: String, release: MachaReleaseInfo) {
        let alert = NSAlert()
        alert.messageText = "A new version of macHA is available"
        alert.informativeText = "macHA \(release.version) is available (you have \(currentVersion)). Core will stop briefly while macHA updates and relaunches."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Install & Relaunch")
        let hasNotes = release.releaseNotesURL != nil
        if hasNotes {
            alert.addButton(withTitle: "Release Notes")
        }
        alert.addButton(withTitle: "Later")
        NSApplication.shared.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            performMachaUpdate()
        } else if hasNotes, response == .alertSecondButtonReturn, let url = release.releaseNotesURL {
            _ = openURL(url)
        }
    }

    private func performMachaUpdate() {
        guard !isUpdatingMacha, let supervisor else { return }
        isUpdatingMacha = true
        updateMenu()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await supervisor.updateMacha()
            } catch {
                self.isUpdatingMacha = false
                self.updateMenu()
                let alert = NSAlert()
                alert.messageText = "Could not update macHA"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                NSApplication.shared.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc func openPreferences() {
        let locationPermission: WiFiLocationPermissionController
        if let existingPermission = wifiLocationPermission {
            locationPermission = existingPermission
        } else {
            locationPermission = WiFiLocationPermissionController()
            locationPermission.onStatusChange = { [weak self] status in
                self?.preferencesWindowController?.updateWiFiLocationStatus(status)
            }
            wifiLocationPermission = locationPermission
        }

        let controller: PreferencesWindowController
        if let existing = preferencesWindowController {
            controller = existing
        } else {
            let directory = resolvedDataDirectory()
            let loadedPreferences = try? MachaPreferences(defaults: defaults)
            let initialOrigins = loadedPreferences?.sharedFolderOrigins ?? .default
            let initialAllowHostPowerControl = loadedPreferences?.allowHostPowerControl ?? false
            let initialBluetoothProxyEnabled = loadedPreferences?.bluetoothProxyEnabled ?? false
            let initialSerialPorts = loadedPreferences?.serialPortConfigurations ?? []
            controller = PreferencesWindowController(
                dataDirectory: directory,
                defaults: defaults,
                initialOrigins: initialOrigins,
                initialAllowHostPowerControl: initialAllowHostPowerControl,
                initialBluetoothProxyEnabled: initialBluetoothProxyEnabled,
                initialSerialPortConfigurations: initialSerialPorts,
                initialWiFiLocationStatus: locationPermission.status,
                initialBluetoothPermissionStatus: bluetoothPermission.status,
                initialMicrophonePermissionStatus: microphonePermission.status,
                initialBluetoothProxyStatus: supervisor?.bluetoothProxyStatus ?? .stopped,
                coreState: supervisor?.state,
                installedApps: supervisor?.installedApps ?? [],
                onOriginsChange: { [weak self] origins in
                    guard let runtime = self?.runtime else { return }
                    Task { await runtime.updateSharedFolderOrigins(origins) }
                },
                onAllowHostPowerControlChange: { [weak self] allow in
                    guard let runtime = self?.runtime else { return }
                    Task { await runtime.updateAllowHostPowerControl(allow) }
                },
                onBluetoothProxyEnabledChange: { [weak self] enabled in
                    guard let runtime = self?.runtime else { return }
                    Task { await runtime.updateBluetoothProxyEnabled(enabled) }
                },
                onSerialPortConfigurationsChange: { [weak self] configurations in
                    guard let runtime = self?.runtime else { return }
                    Task { await runtime.updateSerialPortConfigurations(configurations) }
                },
                requestWiFiLocationAuthorization: { [weak locationPermission] in
                    locationPermission?.requestAuthorization()
                },
                openWiFiLocationSettings: { [weak locationPermission] in
                    locationPermission?.openSystemSettings()
                },
                openBluetoothSettings: { [weak self] in
                    self?.bluetoothPermission.openSystemSettings()
                },
                openMicrophoneSettings: { [weak self] in
                    self?.microphonePermission.openSystemSettings()
                },
                onRestart: { [weak self] restartCore, appSlugs in
                    guard let supervisor = self?.supervisor else { return }
                    if restartCore {
                        supervisor.restart()
                    } else {
                        for slug in appSlugs {
                            supervisor.restartApp(slug)
                        }
                    }
                }
            )
            preferencesWindowController = controller
        }
        controller.updateWiFiLocationStatus(locationPermission.status)
        controller.updateBluetoothPermissionStatus(bluetoothPermission.status)
        controller.updateMicrophonePermissionStatus(microphonePermission.status)
        controller.updateBluetoothProxyStatus(supervisor?.bluetoothProxyStatus ?? .stopped)
        controller.updateRuntimeState(coreState: supervisor?.state, installedApps: supervisor?.installedApps ?? [])
        NSApplication.shared.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private func resolvedDataDirectory() -> URL {
        if let dataDirectory { return dataDirectory }
        if let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) {
            return support.appendingPathComponent("macha")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/macha")
    }

    @objc private func showError() {
        guard let displayedError else { return }
        let alert = NSAlert()
        alert.messageText = "macHA could not run Core"
        alert.informativeText = displayedError
        alert.alertStyle = .warning
        alert.runModal()
    }

    @objc private func openAddress(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let url = URL(string: value),
              openURL(url) else {
            let alert = NSAlert()
            alert.messageText = "Could not open Home Assistant"
            alert.informativeText = "Check your default browser and try again."
            alert.alertStyle = .warning
            alert.runModal()
            return
        }
    }

    @objc private func openAppUI(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let url = URL(string: value),
              openURL(url) else {
            let alert = NSAlert()
            alert.messageText = "Could not open app UI"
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

    @objc private func showSupervisorLogs() {
        guard supervisorLogAvailable, let url = logs?.supervisorLogURL else {
            reportConsoleError(ConsoleLogError(errorDescription: "The Supervisor log file is no longer available."))
            return
        }
        openLog(url, "com.apple.Console") { [weak self] error in
            if let error { self?.reportConsoleError(error) }
        }
    }

    @objc private func showAppLogs(_ sender: NSMenuItem) {
        guard let slug = sender.representedObject as? String,
              appLogAvailable(for: slug), let url = logs?.appLogURL(for: slug) else {
            reportConsoleError(ConsoleLogError(errorDescription: "The app log file is no longer available."))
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
