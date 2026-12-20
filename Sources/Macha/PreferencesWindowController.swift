import AppKit
import MachaCore
import UniformTypeIdentifiers

@MainActor
final class PreferencesWindowController: NSWindowController {
    static let displayedFolders: [SharedFolder] = [.media, .share, .backup]

    private enum MenuItemTag: Int {
        case currentCustom = 1
        case defaultFolder = 2
        case other = 3
    }

    private struct FolderRow {
        let folder: SharedFolder
        let popUpButton: NSPopUpButton
    }

    private let dataDirectory: URL
    private let defaults: UserDefaults
    private let chooseFolder: (SharedFolder, URL) -> URL?
    private let onOriginsChange: (SharedFolderOrigins) -> Void
    private let onAllowHostPowerControlChange: (Bool) -> Void
    private let requestWiFiLocationAuthorization: () -> Void
    private let openWiFiLocationSettings: () -> Void
    private let onRestart: (_ restartCore: Bool, _ appSlugs: [String]) -> Void

    private(set) var origins: SharedFolderOrigins
    private(set) var allowHostPowerControl: Bool
    private(set) var wifiLocationStatus: WiFiLocationStatus
    private(set) var validationError: String?
    private var coreState: CoreState?
    private var installedApps: [InstalledApp] = []
    private var coreRunningOrigins: SharedFolderOrigins?
    private var appRunningOrigins: [String: SharedFolderOrigins] = [:]
    private var restartingCore = false
    private var coreRestartObservedTransition = false
    private var restartingApps: Set<String> = []
    private var appRestartObservedTransition: Set<String> = []
    private var hasChangedFolders = false

    private var rows: [SharedFolder: FolderRow] = [:]
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let restartSeparator = NSBox()
    private let noticeStack = NSStackView()
    private let restartNoticeLabel = NSTextField(wrappingLabelWithString: "")
    private let restartButton = NSButton(title: "Restart", target: nil, action: nil)
    private let restartSpinner = NSProgressIndicator()
    private let hostPowerCheckbox = NSButton(
        checkboxWithTitle: "Allow Home Assistant to reboot and shut down this Mac",
        target: nil,
        action: nil
    )
    private let hostPowerDisclaimerLabel = NSTextField(
        wrappingLabelWithString: "Ensure macHA is configured to launch on boot (for example, in System Settings > General > Login Items). Otherwise, rebooting will make Home Assistant unavailable until you log in and open macHA manually."
    )
    private let wifiLocationStatusLabel = NSTextField(labelWithString: "")
    private let wifiLocationButton = NSButton(title: "", target: nil, action: nil)
    private let wifiLocationDescriptionLabel = NSTextField(
        wrappingLabelWithString: "macOS requires Location Services permission to expose Wi-Fi network names (SSIDs) to Home Assistant."
    )

    var restartNoticeText: String { restartNoticeLabel.stringValue }
    var isRestartNoticeVisible: Bool { !restartNoticeLabel.isHidden }
    var isRestartButtonVisible: Bool { !restartButton.isHidden }
    var canRestartAffected: Bool { !restartButton.isHidden && restartButton.isEnabled }
    var restartButtonTitle: String { restartButton.title }
    var isRestartSpinnerVisible: Bool { !restartSpinner.isHidden }
    var isHostPowerControlEnabled: Bool { hostPowerCheckbox.state == .on }
    var hostPowerDisclaimerText: String { hostPowerDisclaimerLabel.stringValue }
    var wifiLocationStatusText: String { wifiLocationStatusLabel.stringValue }
    var isWiFiLocationButtonVisible: Bool { !wifiLocationButton.isHidden }
    var wifiLocationButtonTitle: String { wifiLocationButton.title }

    private var pendingCoreRestart: Bool {
        guard !restartingCore, case .running = coreState, let baseline = coreRunningOrigins else {
            return false
        }
        return SharedFolder.allCases.contains {
            $0.mountedInCore && origins.customURL(for: $0) != baseline.customURL(for: $0)
        }
    }

    private var pendingAppRestarts: [String] {
        guard !restartingCore else { return [] }
        return installedApps.compactMap { app in
            guard app.state == .running,
                  !restartingApps.contains(app.slug),
                  let baseline = appRunningOrigins[app.slug] else {
                return nil
            }
            let affected = app.sharedFolders.contains {
                origins.customURL(for: $0) != baseline.customURL(for: $0)
            }
            return affected ? app.slug : nil
        }.sorted()
    }

    func popUpButton(for folder: SharedFolder) -> NSPopUpButton? {
        rows[folder]?.popUpButton
    }

    init(
        dataDirectory: URL,
        defaults: UserDefaults = .standard,
        initialOrigins: SharedFolderOrigins,
        initialAllowHostPowerControl: Bool = false,
        initialWiFiLocationStatus: WiFiLocationStatus = .notDetermined,
        coreState: CoreState? = nil,
        installedApps: [InstalledApp] = [],
        chooseFolder: ((SharedFolder, URL) -> URL?)? = nil,
        onOriginsChange: @escaping (SharedFolderOrigins) -> Void,
        onAllowHostPowerControlChange: @escaping (Bool) -> Void = { _ in },
        requestWiFiLocationAuthorization: @escaping () -> Void = {},
        openWiFiLocationSettings: @escaping () -> Void = {},
        onRestart: @escaping (_ restartCore: Bool, _ appSlugs: [String]) -> Void
    ) {
        self.dataDirectory = dataDirectory
        self.defaults = defaults
        self.origins = initialOrigins
        self.allowHostPowerControl = initialAllowHostPowerControl
        self.wifiLocationStatus = initialWiFiLocationStatus
        self.coreState = coreState
        self.installedApps = installedApps
        if case .running = coreState {
            self.coreRunningOrigins = initialOrigins
        }
        for app in installedApps where app.state == .running {
            self.appRunningOrigins[app.slug] = initialOrigins
        }
        self.chooseFolder = chooseFolder ?? Self.presentOpenPanel
        self.onOriginsChange = onOriginsChange
        self.onAllowHostPowerControlChange = onAllowHostPowerControlChange
        self.requestWiFiLocationAuthorization = requestWiFiLocationAuthorization
        self.openWiFiLocationSettings = openWiFiLocationSettings
        self.onRestart = onRestart

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 260),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Preferences"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildUI()
        refreshUI()
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateRuntimeState(coreState: CoreState?, installedApps: [InstalledApp]) {
        let coreIsRunning: Bool = if case .running = coreState { true } else { false }
        let coreIsTransitional: Bool = switch coreState {
        case .stopping, .starting, .downloading: true
        default: false
        }

        if restartingCore {
            if coreIsTransitional {
                coreRestartObservedTransition = true
                coreRunningOrigins = nil
            } else if coreRestartObservedTransition || !coreIsRunning {
                restartingCore = false
                coreRestartObservedTransition = false
                restartingApps.removeAll()
                appRestartObservedTransition.removeAll()
                appRunningOrigins.removeAll()
                coreRunningOrigins = coreIsRunning ? origins : nil
            }
        } else {
            if coreIsRunning {
                if coreRunningOrigins == nil {
                    coreRunningOrigins = origins
                }
            } else {
                if coreIsTransitional && pendingCoreRestart {
                    restartingCore = true
                    coreRestartObservedTransition = true
                }
                coreRunningOrigins = nil
            }
        }

        let appsBySlug = Dictionary(uniqueKeysWithValues: installedApps.map { ($0.slug, $0) })
        let currentlyPendingApps = Set(pendingAppRestarts)
        for slug in Array(appRunningOrigins.keys) {
            if appsBySlug[slug]?.state != .running {
                appRunningOrigins.removeValue(forKey: slug)
            }
        }
        for app in installedApps {
            switch app.state {
            case .running:
                if appRunningOrigins[app.slug] == nil {
                    appRunningOrigins[app.slug] = origins
                }
            case .stopping, .starting:
                if currentlyPendingApps.contains(app.slug) {
                    restartingApps.insert(app.slug)
                    appRestartObservedTransition.insert(app.slug)
                }
            case .stopped, .interrupted:
                break
            }
        }

        if !restartingCore {
            for slug in Array(restartingApps) {
                guard let app = appsBySlug[slug] else {
                    restartingApps.remove(slug)
                    appRestartObservedTransition.remove(slug)
                    continue
                }
                switch app.state {
                case .stopping, .starting:
                    appRestartObservedTransition.insert(slug)
                case .running:
                    if appRestartObservedTransition.contains(slug) {
                        restartingApps.remove(slug)
                        appRestartObservedTransition.remove(slug)
                        appRunningOrigins[slug] = origins
                    }
                case .stopped, .interrupted:
                    restartingApps.remove(slug)
                    appRestartObservedTransition.remove(slug)
                }
            }
        }

        self.coreState = coreState
        self.installedApps = installedApps
        refreshUI()
    }

    @discardableResult
    func selectFolder(_ url: URL, for folder: SharedFolder) -> Bool {
        do {
            let validated = try MachaPreferences.validateSharedFolderOrigin(url, for: folder)
            let defaultPath = folder.defaultURL(in: dataDirectory).standardizedFileURL.path
            let previous = origins
            if validated.standardizedFileURL.path == defaultPath {
                origins.setCustomURL(nil, for: folder)
            } else {
                origins.setCustomURL(validated, for: folder)
            }
            validationError = nil
            if origins != previous {
                persistAndNotify(changed: [folder])
            } else {
                refreshUI()
            }
            return true
        } catch {
            validationError = error.localizedDescription
            refreshUI()
            return false
        }
    }

    func resetFolder(_ folder: SharedFolder) {
        guard origins.isCustom(folder) else { return }
        origins.setCustomURL(nil, for: folder)
        validationError = nil
        persistAndNotify(changed: [folder])
    }

    func setAllowHostPowerControl(_ allow: Bool) {
        guard allowHostPowerControl != allow else { return }
        allowHostPowerControl = allow
        MachaPreferences.saveAllowHostPowerControl(allow, to: defaults)
        onAllowHostPowerControlChange(allow)
        refreshUI()
    }

    func updateWiFiLocationStatus(_ status: WiFiLocationStatus) {
        guard wifiLocationStatus != status else { return }
        wifiLocationStatus = status
        refreshUI()
    }

    @objc func triggerWiFiLocationAction() {
        switch wifiLocationStatus {
        case .notDetermined:
            requestWiFiLocationAuthorization()
        case .denied, .restricted:
            openWiFiLocationSettings()
        case .authorized:
            break
        }
    }

    private func persistAndNotify(changed: Set<SharedFolder>) {
        MachaPreferences.saveSharedFolderOrigins(origins, to: defaults)
        hasChangedFolders = true
        onOriginsChange(origins)
        refreshUI()
    }

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let titleLabel = NSTextField(labelWithString: "Folders")
        titleLabel.font = .boldSystemFont(ofSize: 13)

        let foldersSubtitleLabel = NSTextField(
            wrappingLabelWithString: "Changes to folders take effect after restarting Core or affected apps."
        )
        foldersSubtitleLabel.font = .systemFont(ofSize: 11)
        foldersSubtitleLabel.textColor = .secondaryLabelColor

        let foldersHeaderStack = NSStackView(views: [titleLabel, foldersSubtitleLabel])
        foldersHeaderStack.orientation = .vertical
        foldersHeaderStack.alignment = .leading
        foldersHeaderStack.spacing = 4

        let grid = NSGridView(views: Self.displayedFolders.enumerated().map { index, folder in
            let nameLabel = NSTextField(labelWithString: "\(folder.displayName):")
            nameLabel.font = .systemFont(ofSize: 13)
            nameLabel.setContentHuggingPriority(.required, for: .horizontal)

            let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
            popUp.tag = index
            popUp.target = self
            popUp.action = #selector(folderSelectionChanged(_:))
            popUp.setContentHuggingPriority(.defaultLow, for: .horizontal)
            popUp.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true

            rows[folder] = FolderRow(folder: folder, popUpButton: popUp)
            return [nameLabel, popUp]
        })
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.yPlacement = .center
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true

        let separator = NSBox()
        separator.boxType = .separator

        hostPowerCheckbox.target = self
        hostPowerCheckbox.action = #selector(hostPowerControlChanged(_:))

        hostPowerDisclaimerLabel.font = .systemFont(ofSize: 11)
        hostPowerDisclaimerLabel.textColor = .secondaryLabelColor
        hostPowerDisclaimerLabel.translatesAutoresizingMaskIntoConstraints = false

        let checkboxTitleInset = hostPowerCheckbox.cell?.titleRect(
            forBounds: NSRect(origin: .zero, size: hostPowerCheckbox.fittingSize)
        ).minX ?? 20
        let disclaimerContainer = NSView()
        disclaimerContainer.translatesAutoresizingMaskIntoConstraints = false
        disclaimerContainer.addSubview(hostPowerDisclaimerLabel)

        let hostStack = NSStackView(views: [hostPowerCheckbox, disclaimerContainer])
        hostStack.orientation = .vertical
        hostStack.alignment = .leading
        hostStack.spacing = 4

        let wifiSeparator = NSBox()
        wifiSeparator.boxType = .separator

        wifiLocationStatusLabel.font = .systemFont(ofSize: 13)
        wifiLocationStatusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        wifiLocationButton.target = self
        wifiLocationButton.action = #selector(triggerWiFiLocationAction)
        wifiLocationButton.controlSize = .regular
        wifiLocationButton.setContentHuggingPriority(.required, for: .horizontal)

        let wifiRow = NSStackView(views: [wifiLocationStatusLabel, wifiLocationButton])
        wifiRow.orientation = .horizontal
        wifiRow.alignment = .centerY
        wifiRow.spacing = 8

        wifiLocationDescriptionLabel.font = .systemFont(ofSize: 11)
        wifiLocationDescriptionLabel.textColor = .secondaryLabelColor

        let wifiStack = NSStackView(views: [wifiRow, wifiLocationDescriptionLabel])
        wifiStack.orientation = .vertical
        wifiStack.alignment = .leading
        wifiStack.spacing = 4

        restartSeparator.boxType = .separator

        restartNoticeLabel.font = .systemFont(ofSize: 11)
        restartNoticeLabel.textColor = .secondaryLabelColor

        restartButton.target = self
        restartButton.action = #selector(restartAffected)
        restartButton.controlSize = .regular
        restartButton.hasDestructiveAction = true
        restartButton.bezelColor = .systemRed
        restartButton.setContentHuggingPriority(.defaultLow, for: .horizontal)

        restartSpinner.style = .spinning
        restartSpinner.controlSize = .small
        restartSpinner.isDisplayedWhenStopped = false
        restartSpinner.isHidden = true
        restartSpinner.translatesAutoresizingMaskIntoConstraints = false
        restartButton.addSubview(restartSpinner)

        noticeStack.setViews([restartButton, restartNoticeLabel], in: .leading)
        noticeStack.orientation = .vertical
        noticeStack.alignment = .leading
        noticeStack.spacing = 8

        let mainStack = NSStackView(views: [
            foldersHeaderStack,
            grid,
            errorLabel,
            separator,
            hostStack,
            wifiSeparator,
            wifiStack,
            restartSeparator,
            noticeStack
        ])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 20),
            mainStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            mainStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            mainStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -20),
            foldersHeaderStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            foldersSubtitleLabel.widthAnchor.constraint(equalTo: foldersHeaderStack.widthAnchor),
            grid.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            errorLabel.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            separator.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            hostStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            disclaimerContainer.widthAnchor.constraint(equalTo: hostStack.widthAnchor),
            hostPowerDisclaimerLabel.topAnchor.constraint(equalTo: disclaimerContainer.topAnchor),
            hostPowerDisclaimerLabel.bottomAnchor.constraint(equalTo: disclaimerContainer.bottomAnchor),
            hostPowerDisclaimerLabel.leadingAnchor.constraint(
                equalTo: disclaimerContainer.leadingAnchor,
                constant: max(checkboxTitleInset, 18)
            ),
            hostPowerDisclaimerLabel.trailingAnchor.constraint(equalTo: disclaimerContainer.trailingAnchor),
            wifiSeparator.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            wifiStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            wifiRow.widthAnchor.constraint(equalTo: wifiStack.widthAnchor),
            wifiLocationDescriptionLabel.widthAnchor.constraint(equalTo: wifiStack.widthAnchor),
            restartSeparator.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            noticeStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            restartButton.widthAnchor.constraint(equalTo: noticeStack.widthAnchor),
            restartNoticeLabel.widthAnchor.constraint(equalTo: noticeStack.widthAnchor),
            restartSpinner.leadingAnchor.constraint(equalTo: restartButton.leadingAnchor, constant: 10),
            restartSpinner.centerYAnchor.constraint(equalTo: restartButton.centerYAnchor)
        ])
    }

    private func refreshUI() {
        hostPowerCheckbox.state = allowHostPowerControl ? .on : .off
        switch wifiLocationStatus {
        case .notDetermined:
            wifiLocationStatusLabel.stringValue = "Wi-Fi network names: Not allowed"
            wifiLocationButton.title = "Grant Location Access…"
            wifiLocationButton.isHidden = false
        case .authorized:
            wifiLocationStatusLabel.stringValue = "Wi-Fi network names: Allowed"
            wifiLocationButton.title = ""
            wifiLocationButton.isHidden = true
        case .denied:
            wifiLocationStatusLabel.stringValue = "Wi-Fi network names: Denied"
            wifiLocationButton.title = "Open Location Settings…"
            wifiLocationButton.isHidden = false
        case .restricted:
            wifiLocationStatusLabel.stringValue = "Wi-Fi network names: Restricted"
            wifiLocationButton.title = "Open Location Settings…"
            wifiLocationButton.isHidden = false
        }
        for folder in Self.displayedFolders {
            guard let row = rows[folder] else { continue }
            rebuildPopUp(row.popUpButton, for: folder)
        }

        if let validationError {
            errorLabel.stringValue = validationError
            errorLabel.isHidden = false
        } else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
        }

        let needsCore = pendingCoreRestart
        let pendingApps = pendingAppRestarts
        let needsApps = !pendingApps.isEmpty
        let isRestarting = restartingCore || !restartingApps.isEmpty

        if needsCore || needsApps {
            restartSeparator.isHidden = false
            noticeStack.isHidden = false
            restartButton.isHidden = false
            restartButton.isEnabled = true
            restartSpinner.stopAnimation(nil)
            restartSpinner.isHidden = true
            restartNoticeLabel.isHidden = false
            restartNoticeLabel.textColor = .systemRed
            if needsCore && needsApps {
                restartButton.title = "Restart Core & Apps"
                restartNoticeLabel.stringValue =
                    "Restart Core and affected apps for updated folder mappings to take effect."
            } else if needsCore {
                restartButton.title = "Restart Core"
                restartNoticeLabel.stringValue =
                    "Restart Core for updated folder mappings to take effect."
            } else if pendingApps.count == 1 {
                restartButton.title = "Restart App"
                restartNoticeLabel.stringValue =
                    "Restart the affected app for updated folder mappings to take effect."
            } else {
                restartButton.title = "Restart Apps"
                restartNoticeLabel.stringValue =
                    "Restart affected apps for updated folder mappings to take effect."
            }
        } else if isRestarting {
            restartSeparator.isHidden = false
            noticeStack.isHidden = false
            restartButton.isHidden = false
            restartButton.isEnabled = false
            restartButton.title = "Restarting…"
            restartSpinner.isHidden = false
            restartSpinner.startAnimation(nil)
            restartNoticeLabel.stringValue = ""
            restartNoticeLabel.isHidden = true
        } else {
            restartButton.isHidden = true
            restartButton.isEnabled = false
            restartSpinner.stopAnimation(nil)
            restartSpinner.isHidden = true
            if hasChangedFolders {
                restartSeparator.isHidden = false
                noticeStack.isHidden = false
                restartNoticeLabel.isHidden = false
                restartNoticeLabel.stringValue =
                    "Updated folder mappings will take effect the next time Core or an app starts."
                restartNoticeLabel.textColor = .secondaryLabelColor
            } else {
                restartSeparator.isHidden = true
                noticeStack.isHidden = true
                restartNoticeLabel.stringValue = ""
                restartNoticeLabel.isHidden = true
            }
        }

        if let window, let contentView = window.contentView {
            contentView.layoutSubtreeIfNeeded()
            let fitting = contentView.fittingSize
            if fitting.height > 0 {
                window.setContentSize(NSSize(width: max(440, fitting.width), height: fitting.height))
            }
        }
    }

    private func rebuildPopUp(_ popUp: NSPopUpButton, for folder: SharedFolder) {
        popUp.removeAllItems()
        let defaultURL = folder.defaultURL(in: dataDirectory)
        let customURL = origins.customURL(for: folder)

        if let customURL {
            let customItem = NSMenuItem(title: customURL.lastPathComponent, action: nil, keyEquivalent: "")
            customItem.image = folderIcon(for: customURL)
            customItem.tag = MenuItemTag.currentCustom.rawValue
            customItem.toolTip = (customURL.path as NSString).abbreviatingWithTildeInPath
            popUp.menu?.addItem(customItem)

            let defaultItem = NSMenuItem(title: "Default", action: nil, keyEquivalent: "")
            defaultItem.image = folderIcon(for: defaultURL)
            defaultItem.tag = MenuItemTag.defaultFolder.rawValue
            defaultItem.toolTip = (defaultURL.path as NSString).abbreviatingWithTildeInPath
            popUp.menu?.addItem(defaultItem)

            popUp.select(customItem)
            popUp.toolTip = (customURL.path as NSString).abbreviatingWithTildeInPath
        } else {
            let defaultItem = NSMenuItem(title: "Default", action: nil, keyEquivalent: "")
            defaultItem.image = folderIcon(for: defaultURL)
            defaultItem.tag = MenuItemTag.defaultFolder.rawValue
            defaultItem.toolTip = (defaultURL.path as NSString).abbreviatingWithTildeInPath
            popUp.menu?.addItem(defaultItem)

            popUp.select(defaultItem)
            popUp.toolTip = (defaultURL.path as NSString).abbreviatingWithTildeInPath
        }

        popUp.menu?.addItem(.separator())

        let otherItem = NSMenuItem(title: "Other…", action: nil, keyEquivalent: "")
        otherItem.tag = MenuItemTag.other.rawValue
        popUp.menu?.addItem(otherItem)
    }

    private func folderIcon(for url: URL) -> NSImage {
        let icon: NSImage
        if FileManager.default.fileExists(atPath: url.path) {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            icon = NSWorkspace.shared.icon(for: .folder)
        }
        let copy = icon.copy() as? NSImage ?? icon
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }

    @objc private func folderSelectionChanged(_ sender: NSPopUpButton) {
        let folders = Self.displayedFolders
        guard folders.indices.contains(sender.tag) else { return }
        let folder = folders[sender.tag]
        guard let selectedTag = sender.selectedItem?.tag,
              let choice = MenuItemTag(rawValue: selectedTag) else {
            refreshUI()
            return
        }
        switch choice {
        case .currentCustom:
            break
        case .defaultFolder:
            resetFolder(folder)
        case .other:
            let currentURL = origins.resolvedURL(for: folder, in: dataDirectory)
            let selected = chooseFolder(folder, currentURL)
            NSApplication.shared.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            if let selected {
                selectFolder(selected, for: folder)
            } else {
                refreshUI()
            }
        }
    }

    @objc private func hostPowerControlChanged(_ sender: NSButton) {
        setAllowHostPowerControl(sender.state == .on)
    }

    @objc func restartAffected() {
        let shouldRestartCore = pendingCoreRestart
        let appSlugs = pendingAppRestarts
        guard shouldRestartCore || !appSlugs.isEmpty else { return }
        if shouldRestartCore {
            restartingCore = true
            coreRestartObservedTransition = false
            restartingApps.formUnion(appSlugs)
        } else {
            restartingApps.formUnion(appSlugs)
        }
        refreshUI()
        onRestart(shouldRestartCore, appSlugs)
    }

    private static func presentOpenPanel(for folder: SharedFolder, currentURL: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose \(folder.displayName) Folder"
        panel.prompt = "Select"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if FileManager.default.fileExists(atPath: currentURL.path) {
            panel.directoryURL = currentURL
        }
        return panel.runModal() == .OK ? panel.url : nil
    }
}
