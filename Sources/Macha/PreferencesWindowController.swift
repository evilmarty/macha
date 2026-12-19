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
    private let onRestart: (_ restartCore: Bool, _ appSlugs: [String]) -> Void

    private(set) var origins: SharedFolderOrigins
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
    private let restartNoticeLabel = NSTextField(wrappingLabelWithString: "")
    private let restartButton = NSButton(title: "Restart", target: nil, action: nil)
    private let restartSpinner = NSProgressIndicator()

    var restartNoticeText: String { restartNoticeLabel.stringValue }
    var isRestartNoticeVisible: Bool { !restartNoticeLabel.isHidden }
    var isRestartButtonVisible: Bool { !restartButton.isHidden }
    var canRestartAffected: Bool { !restartButton.isHidden && restartButton.isEnabled }
    var restartButtonTitle: String { restartButton.title }
    var isRestartSpinnerVisible: Bool { !restartSpinner.isHidden }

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
        coreState: CoreState? = nil,
        installedApps: [InstalledApp] = [],
        chooseFolder: ((SharedFolder, URL) -> URL?)? = nil,
        onOriginsChange: @escaping (SharedFolderOrigins) -> Void,
        onRestart: @escaping (_ restartCore: Bool, _ appSlugs: [String]) -> Void
    ) {
        self.dataDirectory = dataDirectory
        self.defaults = defaults
        self.origins = initialOrigins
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

        let noticeStack = NSStackView(views: [restartButton, restartNoticeLabel])
        noticeStack.orientation = .vertical
        noticeStack.alignment = .leading
        noticeStack.spacing = 8

        let separator = NSBox()
        separator.boxType = .separator

        let mainStack = NSStackView(views: [
            titleLabel,
            grid,
            errorLabel,
            separator,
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
            grid.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            errorLabel.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            separator.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            noticeStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            restartButton.widthAnchor.constraint(equalTo: noticeStack.widthAnchor),
            restartNoticeLabel.widthAnchor.constraint(equalTo: noticeStack.widthAnchor),
            restartSpinner.leadingAnchor.constraint(equalTo: restartButton.leadingAnchor, constant: 10),
            restartSpinner.centerYAnchor.constraint(equalTo: restartButton.centerYAnchor)
        ])
    }

    private func refreshUI() {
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
            restartNoticeLabel.isHidden = false
            if hasChangedFolders {
                restartNoticeLabel.stringValue =
                    "Updated folder mappings will take effect the next time Core or an app starts."
            } else {
                restartNoticeLabel.stringValue =
                    "Changes to folders take effect after restarting Core or affected apps."
            }
            restartNoticeLabel.textColor = .secondaryLabelColor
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
