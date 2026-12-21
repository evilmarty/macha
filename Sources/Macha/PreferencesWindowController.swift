import AppKit
import MachaCore
import UniformTypeIdentifiers

@MainActor
final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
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
    private let availableSerialDeviceInfos: () -> [HostSerialDeviceInfo]
    private let onOriginsChange: (SharedFolderOrigins) -> Void
    private let onAllowHostPowerControlChange: (Bool) -> Void
    private let onBluetoothProxyEnabledChange: (Bool) -> Void
    private let onSerialPortConfigurationsChange: ([SerialPortConfiguration]) -> Void
    private let requestWiFiLocationAuthorization: () -> Void
    private let openWiFiLocationSettings: () -> Void
    private let openBluetoothSettings: () -> Void
    private let openMicrophoneSettings: () -> Void
    private let onRestart: (_ restartCore: Bool, _ appSlugs: [String]) -> Void

    private(set) var origins: SharedFolderOrigins
    private(set) var allowHostPowerControl: Bool
    private(set) var bluetoothProxyEnabled: Bool
    private(set) var serialPortConfigurations: [SerialPortConfiguration]
    private(set) var detectedSerialDeviceInfos: [HostSerialDeviceInfo] = []
    var detectedSerialDevices: [String] { detectedSerialDeviceInfos.map(\.devicePath) }
    private(set) var wifiLocationStatus: WiFiLocationStatus
    private(set) var bluetoothPermissionStatus: BluetoothPermissionStatus
    private(set) var microphonePermissionStatus: MicrophonePermissionStatus
    private(set) var bluetoothProxyStatus: BluetoothProxyStatus
    private(set) var validationError: String?
    private var coreState: CoreState?
    private var installedApps: [InstalledApp] = []
    private var coreRunningOrigins: SharedFolderOrigins?
    private var coreRunningSerialPorts: [SerialPortConfiguration]?
    private var appRunningOrigins: [String: SharedFolderOrigins] = [:]
    private var appRunningSerialPorts: [String: [SerialPortConfiguration]] = [:]
    private var restartingCore = false
    private var coreRestartObservedTransition = false
    private var restartingApps: Set<String> = []
    private var appRestartObservedTransition: Set<String> = []
    private var hasChangedFolders = false
    private var hasChangedSerialPorts = false

    private var rows: [SharedFolder: FolderRow] = [:]
    private let serialPortsListStack = NSStackView()
    private let serialRefreshButton = NSButton(frame: .zero)
    private let serialRefreshImageView = NSImageView()
    private var serialDeviceOrder: [String] = []
    private var serialDeviceMonitor: HostUSBSerialMonitor?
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
    private let bluetoothProxyCheckbox = NSButton(
        checkboxWithTitle: "Share this Mac's Bluetooth with Home Assistant",
        target: nil,
        action: nil
    )
    private let bluetoothProxyDescriptionLabel = NSTextField(
        wrappingLabelWithString: "Exposes nearby Bluetooth Low Energy devices to Home Assistant via the ESPHome Bluetooth Proxy integration. Takes effect immediately."
    )
    private let bluetoothProxyStatusLabel = NSTextField(wrappingLabelWithString: "")
    private let bluetoothProxyStatusContainer = NSView()
    private let bluetoothPermissionBanner = NSBox()
    private let bluetoothPermissionTitleLabel = NSTextField(wrappingLabelWithString: "")
    private let bluetoothPermissionButton = NSButton(title: "Open Bluetooth Settings…", target: nil, action: nil)
    private let bluetoothPermissionDescriptionLabel = NSTextField(
        wrappingLabelWithString: "macOS requires Bluetooth permission for macHA to scan for nearby Bluetooth devices."
    )
    private let wifiLocationBanner = NSBox()
    private let wifiLocationTitleLabel = NSTextField(wrappingLabelWithString: "")
    private let wifiLocationButton = NSButton(title: "", target: nil, action: nil)
    private let wifiLocationDescriptionLabel = NSTextField(
        wrappingLabelWithString: "macOS requires Location Services permission to expose Wi-Fi network names (SSIDs) to Home Assistant."
    )
    private let microphonePermissionBanner = NSBox()
    private let microphonePermissionTitleLabel = NSTextField(wrappingLabelWithString: "")
    private let microphonePermissionButton = NSButton(title: "Open Microphone Settings…", target: nil, action: nil)
    private let microphonePermissionDescriptionLabel = NSTextField(
        wrappingLabelWithString: "macOS requires Microphone permission for Home Assistant apps that capture audio input."
    )

    var restartNoticeText: String { restartNoticeLabel.stringValue }
    var isRestartNoticeVisible: Bool { !restartNoticeLabel.isHidden }
    var isRestartButtonVisible: Bool { !restartButton.isHidden }
    var canRestartAffected: Bool { !restartButton.isHidden && restartButton.isEnabled }
    var restartButtonTitle: String { restartButton.title }
    var isRestartSpinnerVisible: Bool { !restartSpinner.isHidden }
    var isHostPowerControlEnabled: Bool { hostPowerCheckbox.state == .on }
    var hostPowerDisclaimerText: String { hostPowerDisclaimerLabel.stringValue }
    var isBluetoothProxyEnabled: Bool { bluetoothProxyCheckbox.state == .on }
    var isBluetoothProxyStatusVisible: Bool { !bluetoothProxyStatusContainer.isHidden }
    var bluetoothProxyStatusText: String { bluetoothProxyStatusLabel.stringValue }
    var isBluetoothPermissionBannerVisible: Bool { !bluetoothPermissionBanner.isHidden }
    var bluetoothPermissionBannerTitle: String { bluetoothPermissionTitleLabel.stringValue }
    var isMicrophonePermissionBannerVisible: Bool { !microphonePermissionBanner.isHidden }
    var microphonePermissionBannerTitle: String { microphonePermissionTitleLabel.stringValue }
    var isWiFiLocationBannerVisible: Bool { !wifiLocationBanner.isHidden }
    var wifiLocationBannerTitle: String { wifiLocationTitleLabel.stringValue }
    var wifiLocationBannerDescription: String { wifiLocationDescriptionLabel.stringValue }
    var isWiFiLocationButtonVisible: Bool { !wifiLocationBanner.isHidden && !wifiLocationButton.isHidden }
    var wifiLocationButtonTitle: String { wifiLocationButton.title }

    private var pendingCoreRestart: Bool {
        guard !restartingCore, case .running = coreState, let baseline = coreRunningOrigins else {
            return false
        }
        let folderChanged = SharedFolder.allCases.contains {
            $0.mountedInCore && origins.customURL(for: $0) != baseline.customURL(for: $0)
        }
        let serialChanged: Bool = if let serialBaseline = coreRunningSerialPorts {
            serialPortConfigurations != serialBaseline
        } else {
            false
        }
        return folderChanged || serialChanged
    }

    private var pendingAppRestarts: [String] {
        guard !restartingCore else { return [] }
        return installedApps.compactMap { app in
            guard app.state == .running,
                  !restartingApps.contains(app.slug) else {
                return nil
            }
            let folderAffected: Bool = if let baseline = appRunningOrigins[app.slug] {
                app.sharedFolders.contains {
                    origins.customURL(for: $0) != baseline.customURL(for: $0)
                }
            } else {
                false
            }
            let serialAffected: Bool = if app.usesUART, let baseline = appRunningSerialPorts[app.slug] {
                serialPortConfigurations != baseline
            } else {
                false
            }
            return (folderAffected || serialAffected) ? app.slug : nil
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
        initialBluetoothProxyEnabled: Bool = false,
        initialSerialPortConfigurations: [SerialPortConfiguration] = [],
        initialWiFiLocationStatus: WiFiLocationStatus = .notDetermined,
        initialBluetoothPermissionStatus: BluetoothPermissionStatus = .notDetermined,
        initialMicrophonePermissionStatus: MicrophonePermissionStatus = .notDetermined,
        initialBluetoothProxyStatus: BluetoothProxyStatus = .stopped,
        coreState: CoreState? = nil,
        installedApps: [InstalledApp] = [],
        chooseFolder: ((SharedFolder, URL) -> URL?)? = nil,
        availableSerialDevices: (() -> [String])? = nil,
        availableSerialDeviceInfos: (() -> [HostSerialDeviceInfo])? = nil,
        onOriginsChange: @escaping (SharedFolderOrigins) -> Void,
        onAllowHostPowerControlChange: @escaping (Bool) -> Void = { _ in },
        onBluetoothProxyEnabledChange: @escaping (Bool) -> Void = { _ in },
        onSerialPortConfigurationsChange: @escaping ([SerialPortConfiguration]) -> Void = { _ in },
        requestWiFiLocationAuthorization: @escaping () -> Void = {},
        openWiFiLocationSettings: @escaping () -> Void = {},
        openBluetoothSettings: @escaping () -> Void = {},
        openMicrophoneSettings: @escaping () -> Void = {},
        onRestart: @escaping (_ restartCore: Bool, _ appSlugs: [String]) -> Void
    ) {
        self.dataDirectory = dataDirectory
        self.defaults = defaults
        self.origins = initialOrigins
        self.allowHostPowerControl = initialAllowHostPowerControl
        self.bluetoothProxyEnabled = initialBluetoothProxyEnabled
        self.serialPortConfigurations = initialSerialPortConfigurations.sorted { $0.devicePath < $1.devicePath }
        if let availableSerialDeviceInfos {
            self.availableSerialDeviceInfos = availableSerialDeviceInfos
        } else if let availableSerialDevices {
            self.availableSerialDeviceInfos = {
                availableSerialDevices().map { HostSerialDeviceInfo(devicePath: $0) }
            }
        } else {
            self.availableSerialDeviceInfos = { SerialPortConfiguration.availableHostDeviceInfos() }
        }
        self.detectedSerialDeviceInfos = self.availableSerialDeviceInfos()
        self.wifiLocationStatus = initialWiFiLocationStatus
        self.bluetoothPermissionStatus = initialBluetoothPermissionStatus
        self.microphonePermissionStatus = initialMicrophonePermissionStatus
        self.bluetoothProxyStatus = initialBluetoothProxyStatus
        self.coreState = coreState
        self.installedApps = installedApps
        if case .running = coreState {
            self.coreRunningOrigins = initialOrigins
            self.coreRunningSerialPorts = self.serialPortConfigurations
        }
        for app in installedApps where app.state == .running {
            self.appRunningOrigins[app.slug] = initialOrigins
            if app.usesUART {
                self.appRunningSerialPorts[app.slug] = self.serialPortConfigurations
            }
        }
        self.chooseFolder = chooseFolder ?? Self.presentOpenPanel
        self.onOriginsChange = onOriginsChange
        self.onAllowHostPowerControlChange = onAllowHostPowerControlChange
        self.onBluetoothProxyEnabledChange = onBluetoothProxyEnabledChange
        self.onSerialPortConfigurationsChange = onSerialPortConfigurationsChange
        self.requestWiFiLocationAuthorization = requestWiFiLocationAuthorization
        self.openWiFiLocationSettings = openWiFiLocationSettings
        self.openBluetoothSettings = openBluetoothSettings
        self.openMicrophoneSettings = openMicrophoneSettings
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
        window.delegate = self
        buildUI()
        refreshUI()
        window.center()
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        reloadSerialDevices()
        startMonitoringSerialDevices()
    }

    override func close() {
        stopMonitoringSerialDevices()
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        stopMonitoringSerialDevices()
    }

    private func startMonitoringSerialDevices() {
        guard serialDeviceMonitor == nil else { return }
        serialDeviceMonitor = HostUSBSerialMonitor { [weak self] in
            DispatchQueue.main.async {
                self?.reloadSerialDevices()
            }
        }
    }

    private func stopMonitoringSerialDevices() {
        serialDeviceMonitor?.stop()
        serialDeviceMonitor = nil
    }

    private func reloadSerialDevices() {
        detectedSerialDeviceInfos = availableSerialDeviceInfos()
        refreshUI()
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
                coreRunningSerialPorts = nil
            } else if coreRestartObservedTransition || !coreIsRunning {
                restartingCore = false
                coreRestartObservedTransition = false
                restartingApps.removeAll()
                appRestartObservedTransition.removeAll()
                appRunningOrigins.removeAll()
                appRunningSerialPorts.removeAll()
                coreRunningOrigins = coreIsRunning ? origins : nil
                coreRunningSerialPorts = coreIsRunning ? serialPortConfigurations : nil
            }
        } else {
            if coreIsRunning {
                if coreRunningOrigins == nil {
                    coreRunningOrigins = origins
                }
                if coreRunningSerialPorts == nil {
                    coreRunningSerialPorts = serialPortConfigurations
                }
            } else {
                if coreIsTransitional && pendingCoreRestart {
                    restartingCore = true
                    coreRestartObservedTransition = true
                }
                coreRunningOrigins = nil
                coreRunningSerialPorts = nil
            }
        }

        let appsBySlug = Dictionary(uniqueKeysWithValues: installedApps.map { ($0.slug, $0) })
        let currentlyPendingApps = Set(pendingAppRestarts)
        for slug in Array(appRunningOrigins.keys) {
            if appsBySlug[slug]?.state != .running {
                appRunningOrigins.removeValue(forKey: slug)
            }
        }
        for slug in Array(appRunningSerialPorts.keys) {
            if appsBySlug[slug]?.state != .running {
                appRunningSerialPorts.removeValue(forKey: slug)
            }
        }
        for app in installedApps {
            switch app.state {
            case .running:
                if appRunningOrigins[app.slug] == nil {
                    appRunningOrigins[app.slug] = origins
                }
                if app.usesUART, appRunningSerialPorts[app.slug] == nil {
                    appRunningSerialPorts[app.slug] = serialPortConfigurations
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
                        if app.usesUART {
                            appRunningSerialPorts[slug] = serialPortConfigurations
                        }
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

    func setSerialPortEnabled(_ enabled: Bool, devicePath: String) {
        guard SerialPortConfiguration.isValidDevicePath(devicePath) else { return }
        var updated = serialPortConfigurations
        if enabled {
            if !updated.contains(where: { $0.devicePath == devicePath }) {
                updated.append(SerialPortConfiguration(devicePath: devicePath))
            }
        } else {
            updated.removeAll { $0.devicePath == devicePath }
        }
        updated.sort { $0.devicePath < $1.devicePath }
        guard updated != serialPortConfigurations else { return }
        serialPortConfigurations = updated
        hasChangedSerialPorts = true
        MachaPreferences.saveSerialPortConfigurations(updated, to: defaults)
        onSerialPortConfigurationsChange(updated)
        refreshUI()
    }

    func setSerialPortBaudRate(_ baudRate: UInt32?, for devicePath: String) {
        guard SerialPortConfiguration.isValidDevicePath(devicePath) else { return }
        var updated = serialPortConfigurations
        if let baudRate {
            guard SerialPortConfiguration.isValidBaudRate(baudRate) else { return }
            let config = SerialPortConfiguration(devicePath: devicePath, baudRate: baudRate)
            if let index = updated.firstIndex(where: { $0.devicePath == devicePath }) {
                updated[index] = config
            } else {
                updated.append(config)
            }
        } else {
            updated.removeAll { $0.devicePath == devicePath }
        }
        updated.sort { $0.devicePath < $1.devicePath }
        guard updated != serialPortConfigurations else { return }
        serialPortConfigurations = updated
        hasChangedSerialPorts = true
        MachaPreferences.saveSerialPortConfigurations(updated, to: defaults)
        onSerialPortConfigurationsChange(updated)
        refreshUI()
    }

    @objc func refreshSerialDevices() {
        serialRefreshImageView.addSymbolEffect(.rotate.clockwise, options: .nonRepeating)
        detectedSerialDeviceInfos = availableSerialDeviceInfos()
        refreshUI()
    }

    static func friendlySerialDeviceName(
        for devicePath: String,
        deviceInfo: HostSerialDeviceInfo? = nil,
        connected: Bool = true
    ) -> String {
        if let usbDisplayName = deviceInfo?.displayName {
            return connected ? usbDisplayName : "\(usbDisplayName) (Disconnected)"
        }

        let rawName = URL(fileURLWithPath: devicePath).lastPathComponent
        let stripped = rawName.hasPrefix("cu.") ? String(rawName.dropFirst(3)) : rawName

        let friendly: String
        switch stripped {
        case "Bluetooth-Incoming-Port":
            friendly = "Bluetooth Incoming Port"
        case "debug-console":
            friendly = "Debug Console"
        default:
            if stripped.hasPrefix("usbserial-") {
                let id = String(stripped.dropFirst("usbserial-".count))
                friendly = id.isEmpty ? "USB Serial" : "USB Serial (\(id))"
            } else if stripped.hasPrefix("usbmodem") {
                let id = String(stripped.dropFirst("usbmodem".count)).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
                friendly = id.isEmpty ? "USB Modem" : "USB Modem (\(id))"
            } else if stripped.hasPrefix("SLAB_USBtoUART") {
                let suffix = String(stripped.dropFirst("SLAB_USBtoUART".count)).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
                friendly = suffix.isEmpty ? "Silicon Labs USB-to-UART" : "Silicon Labs USB-to-UART (\(suffix))"
            } else if stripped.hasPrefix("wchusbserial") {
                let id = String(stripped.dropFirst("wchusbserial".count)).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
                friendly = id.isEmpty ? "CH340 USB Serial" : "CH340 USB Serial (\(id))"
            } else {
                friendly = stripped
                    .replacingOccurrences(of: "-", with: " ")
                    .replacingOccurrences(of: "_", with: " ")
            }
        }

        return connected ? friendly : "\(friendly) (Disconnected)"
    }

    func updateWiFiLocationStatus(_ status: WiFiLocationStatus) {
        guard wifiLocationStatus != status else { return }
        wifiLocationStatus = status
        refreshUI()
    }

    func updateBluetoothPermissionStatus(_ status: BluetoothPermissionStatus) {
        guard bluetoothPermissionStatus != status else { return }
        bluetoothPermissionStatus = status
        refreshUI()
    }

    func updateMicrophonePermissionStatus(_ status: MicrophonePermissionStatus) {
        guard microphonePermissionStatus != status else { return }
        microphonePermissionStatus = status
        refreshUI()
    }

    func updateBluetoothProxyStatus(_ status: BluetoothProxyStatus) {
        guard bluetoothProxyStatus != status else { return }
        bluetoothProxyStatus = status
        refreshUI()
    }

    func setBluetoothProxyEnabled(_ enabled: Bool) {
        guard bluetoothProxyEnabled != enabled else { return }
        bluetoothProxyEnabled = enabled
        MachaPreferences.saveBluetoothProxyEnabled(enabled, to: defaults)
        onBluetoothProxyEnabledChange(enabled)
        refreshUI()
    }

    @objc func triggerBluetoothSettingsAction() {
        openBluetoothSettings()
    }

    @objc func triggerMicrophoneSettingsAction() {
        openMicrophoneSettings()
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
            popUp.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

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

        bluetoothProxyCheckbox.target = self
        bluetoothProxyCheckbox.action = #selector(bluetoothProxyChanged(_:))

        bluetoothProxyDescriptionLabel.font = .systemFont(ofSize: 11)
        bluetoothProxyDescriptionLabel.textColor = .secondaryLabelColor
        bluetoothProxyDescriptionLabel.translatesAutoresizingMaskIntoConstraints = false

        let bluetoothDescriptionContainer = NSView()
        bluetoothDescriptionContainer.translatesAutoresizingMaskIntoConstraints = false
        bluetoothDescriptionContainer.addSubview(bluetoothProxyDescriptionLabel)

        bluetoothProxyStatusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        bluetoothProxyStatusLabel.textColor = .secondaryLabelColor
        bluetoothProxyStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        bluetoothProxyStatusContainer.translatesAutoresizingMaskIntoConstraints = false
        bluetoothProxyStatusContainer.addSubview(bluetoothProxyStatusLabel)

        bluetoothPermissionBanner.boxType = .custom
        bluetoothPermissionBanner.cornerRadius = 8
        bluetoothPermissionBanner.borderWidth = 1
        bluetoothPermissionBanner.fillColor = NSColor.systemOrange.withAlphaComponent(0.12)
        bluetoothPermissionBanner.borderColor = NSColor.systemOrange.withAlphaComponent(0.35)
        bluetoothPermissionBanner.contentViewMargins = .zero

        let btBannerIconConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        let btBannerIconView = NSImageView()
        btBannerIconView.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: "Warning"
        )?.withSymbolConfiguration(btBannerIconConfig)
        btBannerIconView.contentTintColor = .systemOrange
        btBannerIconView.setContentHuggingPriority(.required, for: .horizontal)
        btBannerIconView.setContentHuggingPriority(.required, for: .vertical)

        bluetoothPermissionTitleLabel.font = .boldSystemFont(ofSize: 12)
        bluetoothPermissionTitleLabel.textColor = .labelColor
        bluetoothPermissionTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        bluetoothPermissionDescriptionLabel.font = .systemFont(ofSize: 11)
        bluetoothPermissionDescriptionLabel.textColor = .secondaryLabelColor
        bluetoothPermissionDescriptionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        bluetoothPermissionButton.target = self
        bluetoothPermissionButton.action = #selector(triggerBluetoothSettingsAction)
        bluetoothPermissionButton.controlSize = .small
        bluetoothPermissionButton.setContentHuggingPriority(.required, for: .horizontal)

        let btBannerTextStack = NSStackView(views: [
            bluetoothPermissionTitleLabel,
            bluetoothPermissionDescriptionLabel,
            bluetoothPermissionButton
        ])
        btBannerTextStack.orientation = .vertical
        btBannerTextStack.alignment = .leading
        btBannerTextStack.spacing = 4
        btBannerTextStack.setCustomSpacing(8, after: bluetoothPermissionDescriptionLabel)

        let btBannerRow = NSStackView(views: [btBannerIconView, btBannerTextStack])
        btBannerRow.orientation = .horizontal
        btBannerRow.alignment = .top
        btBannerRow.spacing = 10
        btBannerRow.translatesAutoresizingMaskIntoConstraints = false
        bluetoothPermissionBanner.contentView?.addSubview(btBannerRow)

        let bluetoothSeparator = NSBox()
        bluetoothSeparator.boxType = .separator

        let bluetoothStack = NSStackView(views: [
            bluetoothProxyCheckbox,
            bluetoothDescriptionContainer,
            bluetoothProxyStatusContainer,
            bluetoothPermissionBanner
        ])
        bluetoothStack.orientation = .vertical
        bluetoothStack.alignment = .leading
        bluetoothStack.spacing = 4
        bluetoothStack.setCustomSpacing(8, after: bluetoothProxyStatusContainer)

        wifiLocationBanner.boxType = .custom
        wifiLocationBanner.cornerRadius = 8
        wifiLocationBanner.borderWidth = 1
        wifiLocationBanner.fillColor = NSColor.systemOrange.withAlphaComponent(0.12)
        wifiLocationBanner.borderColor = NSColor.systemOrange.withAlphaComponent(0.35)
        wifiLocationBanner.contentViewMargins = .zero

        let bannerIconConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        let bannerIconView = NSImageView()
        bannerIconView.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: "Warning"
        )?.withSymbolConfiguration(bannerIconConfig)
        bannerIconView.contentTintColor = .systemOrange
        bannerIconView.setContentHuggingPriority(.required, for: .horizontal)
        bannerIconView.setContentHuggingPriority(.required, for: .vertical)

        wifiLocationTitleLabel.font = .boldSystemFont(ofSize: 12)
        wifiLocationTitleLabel.textColor = .labelColor
        wifiLocationTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        wifiLocationDescriptionLabel.font = .systemFont(ofSize: 11)
        wifiLocationDescriptionLabel.textColor = .secondaryLabelColor
        wifiLocationDescriptionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        wifiLocationButton.target = self
        wifiLocationButton.action = #selector(triggerWiFiLocationAction)
        wifiLocationButton.controlSize = .small
        wifiLocationButton.setContentHuggingPriority(.required, for: .horizontal)

        let wifiBannerTextStack = NSStackView(views: [
            wifiLocationTitleLabel,
            wifiLocationDescriptionLabel,
            wifiLocationButton
        ])
        wifiBannerTextStack.orientation = .vertical
        wifiBannerTextStack.alignment = .leading
        wifiBannerTextStack.spacing = 4
        wifiBannerTextStack.setCustomSpacing(8, after: wifiLocationDescriptionLabel)

        let wifiBannerRow = NSStackView(views: [bannerIconView, wifiBannerTextStack])
        wifiBannerRow.orientation = .horizontal
        wifiBannerRow.alignment = .top
        wifiBannerRow.spacing = 10
        wifiBannerRow.translatesAutoresizingMaskIntoConstraints = false
        wifiLocationBanner.contentView?.addSubview(wifiBannerRow)

        microphonePermissionBanner.boxType = .custom
        microphonePermissionBanner.cornerRadius = 8
        microphonePermissionBanner.borderWidth = 1
        microphonePermissionBanner.fillColor = NSColor.systemOrange.withAlphaComponent(0.12)
        microphonePermissionBanner.borderColor = NSColor.systemOrange.withAlphaComponent(0.35)
        microphonePermissionBanner.contentViewMargins = .zero

        let micBannerIconView = NSImageView()
        micBannerIconView.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: "Warning"
        )?.withSymbolConfiguration(bannerIconConfig)
        micBannerIconView.contentTintColor = .systemOrange
        micBannerIconView.setContentHuggingPriority(.required, for: .horizontal)
        micBannerIconView.setContentHuggingPriority(.required, for: .vertical)

        microphonePermissionTitleLabel.font = .boldSystemFont(ofSize: 12)
        microphonePermissionTitleLabel.textColor = .labelColor
        microphonePermissionTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        microphonePermissionDescriptionLabel.font = .systemFont(ofSize: 11)
        microphonePermissionDescriptionLabel.textColor = .secondaryLabelColor
        microphonePermissionDescriptionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        microphonePermissionButton.target = self
        microphonePermissionButton.action = #selector(triggerMicrophoneSettingsAction)
        microphonePermissionButton.controlSize = .small
        microphonePermissionButton.setContentHuggingPriority(.required, for: .horizontal)

        let micBannerTextStack = NSStackView(views: [
            microphonePermissionTitleLabel,
            microphonePermissionDescriptionLabel,
            microphonePermissionButton
        ])
        micBannerTextStack.orientation = .vertical
        micBannerTextStack.alignment = .leading
        micBannerTextStack.spacing = 4
        micBannerTextStack.setCustomSpacing(8, after: microphonePermissionDescriptionLabel)

        let micBannerRow = NSStackView(views: [micBannerIconView, micBannerTextStack])
        micBannerRow.orientation = .horizontal
        micBannerRow.alignment = .top
        micBannerRow.spacing = 10
        micBannerRow.translatesAutoresizingMaskIntoConstraints = false
        microphonePermissionBanner.contentView?.addSubview(micBannerRow)

        let serialSeparator = NSBox()
        serialSeparator.boxType = .separator

        let serialTitleLabel = NSTextField(labelWithString: "Serial Ports")
        serialTitleLabel.font = .boldSystemFont(ofSize: 13)
        serialTitleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        serialRefreshButton.title = ""
        serialRefreshButton.isBordered = false
        serialRefreshButton.bezelStyle = .accessoryBarAction
        serialRefreshButton.target = self
        serialRefreshButton.action = #selector(refreshSerialDevices)
        serialRefreshButton.toolTip = "Refresh serial ports"
        serialRefreshButton.setAccessibilityLabel("Refresh serial ports")
        serialRefreshButton.setContentHuggingPriority(.required, for: .horizontal)
        serialRefreshButton.translatesAutoresizingMaskIntoConstraints = false

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        serialRefreshImageView.image = NSImage(
            systemSymbolName: "arrow.clockwise",
            accessibilityDescription: "Refresh serial ports"
        )?.withSymbolConfiguration(symbolConfig)
        serialRefreshImageView.contentTintColor = .secondaryLabelColor
        serialRefreshImageView.translatesAutoresizingMaskIntoConstraints = false
        serialRefreshButton.addSubview(serialRefreshImageView)
        NSLayoutConstraint.activate([
            serialRefreshButton.widthAnchor.constraint(equalToConstant: 22),
            serialRefreshButton.heightAnchor.constraint(equalToConstant: 22),
            serialRefreshImageView.centerXAnchor.constraint(equalTo: serialRefreshButton.centerXAnchor),
            serialRefreshImageView.centerYAnchor.constraint(equalTo: serialRefreshButton.centerYAnchor)
        ])

        let serialHeaderRow = NSStackView(views: [serialTitleLabel, serialRefreshButton])
        serialHeaderRow.orientation = .horizontal
        serialHeaderRow.alignment = .centerY
        serialHeaderRow.spacing = 8

        let serialSubtitleLabel = NSTextField(
            wrappingLabelWithString: "Choose a baud rate to share a serial device with Home Assistant and apps. Changes take effect after restarting."
        )
        serialSubtitleLabel.font = .systemFont(ofSize: 11)
        serialSubtitleLabel.textColor = .secondaryLabelColor

        serialPortsListStack.orientation = .vertical
        serialPortsListStack.alignment = .leading
        serialPortsListStack.spacing = 10

        let serialStack = NSStackView(views: [serialHeaderRow, serialSubtitleLabel, serialPortsListStack])
        serialStack.orientation = .vertical
        serialStack.alignment = .leading
        serialStack.spacing = 8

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
            wifiLocationBanner,
            microphonePermissionBanner,
            foldersHeaderStack,
            grid,
            errorLabel,
            serialSeparator,
            serialStack,
            bluetoothSeparator,
            bluetoothStack,
            separator,
            hostStack,
            restartSeparator,
            noticeStack
        ])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(mainStack)

        var constraints: [NSLayoutConstraint] = [
            mainStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 20),
            mainStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            mainStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            mainStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -20),
            wifiLocationBanner.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            wifiLocationTitleLabel.widthAnchor.constraint(equalTo: wifiBannerTextStack.widthAnchor),
            wifiLocationDescriptionLabel.widthAnchor.constraint(equalTo: wifiBannerTextStack.widthAnchor),
            microphonePermissionBanner.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            microphonePermissionTitleLabel.widthAnchor.constraint(equalTo: micBannerTextStack.widthAnchor),
            microphonePermissionDescriptionLabel.widthAnchor.constraint(equalTo: micBannerTextStack.widthAnchor),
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
            bluetoothSeparator.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            bluetoothStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            bluetoothDescriptionContainer.widthAnchor.constraint(equalTo: bluetoothStack.widthAnchor),
            bluetoothProxyDescriptionLabel.topAnchor.constraint(equalTo: bluetoothDescriptionContainer.topAnchor),
            bluetoothProxyDescriptionLabel.bottomAnchor.constraint(equalTo: bluetoothDescriptionContainer.bottomAnchor),
            bluetoothProxyDescriptionLabel.leadingAnchor.constraint(
                equalTo: bluetoothDescriptionContainer.leadingAnchor,
                constant: max(checkboxTitleInset, 18)
            ),
            bluetoothProxyDescriptionLabel.trailingAnchor.constraint(
                equalTo: bluetoothDescriptionContainer.trailingAnchor
            ),
            bluetoothProxyStatusContainer.widthAnchor.constraint(equalTo: bluetoothStack.widthAnchor),
            bluetoothProxyStatusLabel.topAnchor.constraint(equalTo: bluetoothProxyStatusContainer.topAnchor),
            bluetoothProxyStatusLabel.bottomAnchor.constraint(equalTo: bluetoothProxyStatusContainer.bottomAnchor),
            bluetoothProxyStatusLabel.leadingAnchor.constraint(
                equalTo: bluetoothProxyStatusContainer.leadingAnchor,
                constant: max(checkboxTitleInset, 18)
            ),
            bluetoothProxyStatusLabel.trailingAnchor.constraint(
                equalTo: bluetoothProxyStatusContainer.trailingAnchor
            ),
            bluetoothPermissionBanner.widthAnchor.constraint(equalTo: bluetoothStack.widthAnchor),
            bluetoothPermissionTitleLabel.widthAnchor.constraint(equalTo: btBannerTextStack.widthAnchor),
            bluetoothPermissionDescriptionLabel.widthAnchor.constraint(equalTo: btBannerTextStack.widthAnchor),
            serialSeparator.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            serialStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            serialHeaderRow.widthAnchor.constraint(equalTo: serialStack.widthAnchor),
            serialSubtitleLabel.widthAnchor.constraint(equalTo: serialStack.widthAnchor),
            serialPortsListStack.widthAnchor.constraint(equalTo: serialStack.widthAnchor),
            restartSeparator.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            noticeStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            restartButton.widthAnchor.constraint(equalTo: noticeStack.widthAnchor),
            restartNoticeLabel.widthAnchor.constraint(equalTo: noticeStack.widthAnchor),
            restartSpinner.leadingAnchor.constraint(equalTo: restartButton.leadingAnchor, constant: 10),
            restartSpinner.centerYAnchor.constraint(equalTo: restartButton.centerYAnchor)
        ]
        if let bannerContentView = wifiLocationBanner.contentView {
            constraints.append(contentsOf: [
                wifiBannerRow.topAnchor.constraint(equalTo: bannerContentView.topAnchor, constant: 10),
                wifiBannerRow.bottomAnchor.constraint(equalTo: bannerContentView.bottomAnchor, constant: -10),
                wifiBannerRow.leadingAnchor.constraint(equalTo: bannerContentView.leadingAnchor, constant: 12),
                wifiBannerRow.trailingAnchor.constraint(equalTo: bannerContentView.trailingAnchor, constant: -12)
            ])
        }
        if let btBannerContentView = bluetoothPermissionBanner.contentView {
            constraints.append(contentsOf: [
                btBannerRow.topAnchor.constraint(equalTo: btBannerContentView.topAnchor, constant: 10),
                btBannerRow.bottomAnchor.constraint(equalTo: btBannerContentView.bottomAnchor, constant: -10),
                btBannerRow.leadingAnchor.constraint(equalTo: btBannerContentView.leadingAnchor, constant: 12),
                btBannerRow.trailingAnchor.constraint(equalTo: btBannerContentView.trailingAnchor, constant: -12)
            ])
        }
        if let micBannerContentView = microphonePermissionBanner.contentView {
            constraints.append(contentsOf: [
                micBannerRow.topAnchor.constraint(equalTo: micBannerContentView.topAnchor, constant: 10),
                micBannerRow.bottomAnchor.constraint(equalTo: micBannerContentView.bottomAnchor, constant: -10),
                micBannerRow.leadingAnchor.constraint(equalTo: micBannerContentView.leadingAnchor, constant: 12),
                micBannerRow.trailingAnchor.constraint(equalTo: micBannerContentView.trailingAnchor, constant: -12)
            ])
        }
        NSLayoutConstraint.activate(constraints)
    }

    private func refreshUI() {
        hostPowerCheckbox.state = allowHostPowerControl ? .on : .off
        bluetoothProxyCheckbox.state = bluetoothProxyEnabled ? .on : .off
        if bluetoothProxyEnabled {
            bluetoothProxyStatusContainer.isHidden = false
            bluetoothProxyStatusLabel.stringValue = bluetoothProxyStatus.summaryText
            switch bluetoothPermissionStatus {
            case .denied:
                bluetoothPermissionBanner.isHidden = false
                bluetoothPermissionTitleLabel.stringValue = "Bluetooth permission denied"
            case .restricted:
                bluetoothPermissionBanner.isHidden = false
                bluetoothPermissionTitleLabel.stringValue = "Bluetooth permission restricted"
            case .notDetermined, .authorized:
                bluetoothPermissionBanner.isHidden = true
                bluetoothPermissionTitleLabel.stringValue = ""
            }
        } else {
            bluetoothProxyStatusContainer.isHidden = true
            bluetoothProxyStatusLabel.stringValue = ""
            bluetoothPermissionBanner.isHidden = true
            bluetoothPermissionTitleLabel.stringValue = ""
        }
        switch microphonePermissionStatus {
        case .denied:
            microphonePermissionBanner.isHidden = false
            microphonePermissionTitleLabel.stringValue = "Microphone permission denied"
        case .restricted:
            microphonePermissionBanner.isHidden = false
            microphonePermissionTitleLabel.stringValue = "Microphone permission restricted"
        case .notDetermined, .authorized:
            microphonePermissionBanner.isHidden = true
            microphonePermissionTitleLabel.stringValue = ""
        }
        switch wifiLocationStatus {
        case .notDetermined:
            wifiLocationBanner.isHidden = false
            wifiLocationTitleLabel.stringValue = "Location Services needed for Wi-Fi network names"
            wifiLocationButton.title = "Grant Location Access…"
            wifiLocationButton.isHidden = false
        case .authorized:
            wifiLocationBanner.isHidden = true
            wifiLocationTitleLabel.stringValue = ""
            wifiLocationButton.title = ""
            wifiLocationButton.isHidden = true
        case .denied:
            wifiLocationBanner.isHidden = false
            wifiLocationTitleLabel.stringValue = "Location Services denied for Wi-Fi network names"
            wifiLocationButton.title = "Open Location Settings…"
            wifiLocationButton.isHidden = false
        case .restricted:
            wifiLocationBanner.isHidden = false
            wifiLocationTitleLabel.stringValue = "Location Services restricted for Wi-Fi network names"
            wifiLocationButton.title = "Open Location Settings…"
            wifiLocationButton.isHidden = false
        }
        for folder in Self.displayedFolders {
            guard let row = rows[folder] else { continue }
            rebuildPopUp(row.popUpButton, for: folder)
        }
        rebuildSerialPortRows()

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
                    "Restart Core and affected apps for updated settings to take effect."
            } else if needsCore {
                restartButton.title = "Restart Core"
                restartNoticeLabel.stringValue =
                    "Restart Core for updated folder mappings to take effect."
            } else if pendingApps.count == 1 {
                restartButton.title = "Restart App"
                restartNoticeLabel.stringValue =
                    "Restart the affected app for updated settings to take effect."
            } else {
                restartButton.title = "Restart Apps"
                restartNoticeLabel.stringValue =
                    "Restart affected apps for updated settings to take effect."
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
            if hasChangedFolders || hasChangedSerialPorts {
                restartSeparator.isHidden = false
                noticeStack.isHidden = false
                restartNoticeLabel.isHidden = false
                restartNoticeLabel.stringValue =
                    "Updated settings will take effect the next time Core or an app starts."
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

    private func rebuildSerialPortRows() {
        for view in serialPortsListStack.arrangedSubviews {
            serialPortsListStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let detectedByPath = Dictionary(
            uniqueKeysWithValues: detectedSerialDeviceInfos.map { ($0.devicePath, $0) }
        )
        let configuredByPath = Dictionary(
            uniqueKeysWithValues: serialPortConfigurations.map { ($0.devicePath, $0) }
        )
        let allPaths = Array(Set(detectedByPath.keys).union(configuredByPath.keys)).sorted()
        serialDeviceOrder = allPaths

        if allPaths.isEmpty {
            let emptyLabel = NSTextField(labelWithString: "No serial devices found.")
            emptyLabel.font = .systemFont(ofSize: 12)
            emptyLabel.textColor = .secondaryLabelColor
            serialPortsListStack.addArrangedSubview(emptyLabel)
            return
        }

        var firstSerialPopUp: NSPopUpButton?
        let grid = NSGridView(views: allPaths.enumerated().map { index, path in
            let configured = configuredByPath[path]
            let deviceInfo = detectedByPath[path]
            let isConnected = deviceInfo != nil
            let friendlyName = Self.friendlySerialDeviceName(
                for: path, deviceInfo: deviceInfo, connected: isConnected
            )
            let toolTip: String
            if let vid = deviceInfo?.vendorIDHex, let pid = deviceInfo?.productIDHex {
                toolTip = "\(path) (USB \(vid):\(pid))"
            } else {
                toolTip = path
            }

            let nameLabel = NSTextField(labelWithString: "\(friendlyName):")
            nameLabel.font = .systemFont(ofSize: 13)
            nameLabel.toolTip = toolTip
            nameLabel.setContentHuggingPriority(.required, for: .horizontal)

            let baudPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
            baudPopUp.tag = index
            baudPopUp.target = self
            baudPopUp.action = #selector(serialPortBaudRateChanged(_:))
            baudPopUp.toolTip = toolTip
            baudPopUp.setContentHuggingPriority(.defaultLow, for: .horizontal)
            baudPopUp.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
            if firstSerialPopUp == nil {
                firstSerialPopUp = baudPopUp
            }

            let disabledItem = NSMenuItem(title: "Disabled", action: nil, keyEquivalent: "")
            disabledItem.tag = 0
            baudPopUp.menu?.addItem(disabledItem)
            baudPopUp.menu?.addItem(.separator())

            var rates = SerialPortConfiguration.supportedBaudRates
            if let configured, !rates.contains(configured.baudRate) {
                rates.append(configured.baudRate)
                rates.sort()
            }
            for rate in rates {
                let item = NSMenuItem(title: "\(rate) baud", action: nil, keyEquivalent: "")
                item.tag = Int(rate)
                baudPopUp.menu?.addItem(item)
                if configured?.baudRate == rate {
                    baudPopUp.select(item)
                }
            }
            if configured == nil {
                baudPopUp.select(disabledItem)
            }

            return [nameLabel, baudPopUp]
        })
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.yPlacement = .center
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill

        serialPortsListStack.addArrangedSubview(grid)
        grid.widthAnchor.constraint(equalTo: serialPortsListStack.widthAnchor).isActive = true
        if let firstSerialPopUp,
           let firstFolder = Self.displayedFolders.first,
           let firstFolderPopUp = rows[firstFolder]?.popUpButton {
            firstSerialPopUp.leadingAnchor.constraint(equalTo: firstFolderPopUp.leadingAnchor).isActive = true
        }
    }

    @objc private func serialPortBaudRateChanged(_ sender: NSPopUpButton) {
        guard serialDeviceOrder.indices.contains(sender.tag),
              let rate = sender.selectedItem?.tag else {
            return
        }
        let path = serialDeviceOrder[sender.tag]
        setSerialPortBaudRate(rate > 0 ? UInt32(rate) : nil, for: path)
    }

    @objc private func hostPowerControlChanged(_ sender: NSButton) {
        setAllowHostPowerControl(sender.state == .on)
    }

    @objc private func bluetoothProxyChanged(_ sender: NSButton) {
        setBluetoothProxyEnabled(sender.state == .on)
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
