import AppKit
import MachaCore
import UniformTypeIdentifiers

@MainActor
final class PreferencesWindowController: NSWindowController, NSWindowDelegate {
    static let displayedFolders: [SharedFolder] = [.media, .share, .backup]

    enum MenuItemTag: Int {
        case currentCustom = 1
        case defaultFolder = 2
        case other = 3
    }

    struct FolderRow {
        let folder: SharedFolder
        let popUpButton: NSPopUpButton
    }

    let dataDirectory: URL
    private let defaults: UserDefaults
    let chooseFolder: (SharedFolder, URL) -> URL?
    private let availableSerialDeviceInfos: () -> [HostSerialDeviceInfo]
    private let onOriginsChange: (SharedFolderOrigins) -> Void
    private let onAllowHostPowerControlChange: (Bool) -> Void
    private let onBluetoothProxyEnabledChange: (Bool) -> Void
    private let onSerialPortConfigurationsChange: ([SerialPortConfiguration]) -> Void
    private let requestWiFiLocationAuthorization: () -> Void
    private let openWiFiLocationSettings: () -> Void
    private let openBluetoothSettings: () -> Void
    private let openMicrophoneSettings: () -> Void
    let onRestart: (_ restartCore: Bool, _ appSlugs: [String]) -> Void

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
    var coreState: CoreState?
    var installedApps: [InstalledApp] = []
    private var coreRunningOrigins: SharedFolderOrigins?
    private var coreRunningSerialPorts: [SerialPortConfiguration]?
    private var appRunningOrigins: [String: SharedFolderOrigins] = [:]
    private var appRunningSerialPorts: [String: [SerialPortConfiguration]] = [:]
    var restartingCore = false
    var coreRestartObservedTransition = false
    var restartingApps: Set<String> = []
    var appRestartObservedTransition: Set<String> = []
    var hasChangedFolders = false
    var hasChangedSerialPorts = false

    var rows: [SharedFolder: FolderRow] = [:]
    let serialPortsListStack = NSStackView()
    let serialRefreshButton = NSButton(frame: .zero)
    let serialRefreshImageView = NSImageView()
    var serialDeviceOrder: [String] = []
    private var serialDeviceMonitor: HostUSBSerialMonitor?
    let errorLabel = NSTextField(wrappingLabelWithString: "")
    let restartSeparator = NSBox()
    let noticeStack = NSStackView()
    let restartNoticeLabel = NSTextField(wrappingLabelWithString: "")
    let restartButton = NSButton(title: "Restart", target: nil, action: nil)
    let restartSpinner = NSProgressIndicator()
    let hostPowerCheckbox = NSButton(
        checkboxWithTitle: "Allow Home Assistant to reboot and shut down this Mac",
        target: nil,
        action: nil
    )
    let hostPowerDisclaimerLabel = NSTextField(
        wrappingLabelWithString:
            "Ensure macHA is configured to launch on boot (for example, in System Settings > General > Login Items). Otherwise, rebooting will make Home Assistant unavailable until you log in and open macHA manually."
    )
    let bluetoothProxyCheckbox = NSButton(
        checkboxWithTitle: "Share this Mac's Bluetooth with Home Assistant",
        target: nil,
        action: nil
    )
    let bluetoothProxyDescriptionLabel = NSTextField(
        wrappingLabelWithString:
            "Exposes nearby Bluetooth Low Energy devices to Home Assistant via the ESPHome Bluetooth Proxy integration. Takes effect immediately."
    )
    let bluetoothProxyStatusLabel = NSTextField(wrappingLabelWithString: "")
    let bluetoothProxyStatusContainer = NSView()
    let bluetoothPermissionBanner = NSBox()
    let bluetoothPermissionTitleLabel = NSTextField(wrappingLabelWithString: "")
    let bluetoothPermissionButton = NSButton(title: "Open Bluetooth Settings…", target: nil, action: nil)
    let bluetoothPermissionDescriptionLabel = NSTextField(
        wrappingLabelWithString: "macOS requires Bluetooth permission for macHA to scan for nearby Bluetooth devices."
    )
    let wifiLocationBanner = NSBox()
    let wifiLocationTitleLabel = NSTextField(wrappingLabelWithString: "")
    let wifiLocationButton = NSButton(title: "", target: nil, action: nil)
    let wifiLocationDescriptionLabel = NSTextField(
        wrappingLabelWithString:
            "macOS requires Location Services permission to expose Wi-Fi network names (SSIDs) to Home Assistant."
    )
    let microphonePermissionBanner = NSBox()
    let microphonePermissionTitleLabel = NSTextField(wrappingLabelWithString: "")
    let microphonePermissionButton = NSButton(title: "Open Microphone Settings…", target: nil, action: nil)
    let microphonePermissionDescriptionLabel = NSTextField(
        wrappingLabelWithString:
            "macOS requires Microphone permission for Home Assistant apps that capture audio input."
    )
    let cliStatusLabel = NSTextField(wrappingLabelWithString: "")
    let cliActionButton = NSButton(title: "Install ha CLI…", target: nil, action: nil)
    let cliErrorLabel = NSTextField(wrappingLabelWithString: "")
    var cliInstallStatusProvider: () -> CLIInstallStatus = { CLIInstaller.status() }
    var installCLIAction: () throws -> Void = { try CLIInstaller.install() }
    var uninstallCLIAction: () throws -> Void = { try CLIInstaller.uninstall() }
    var cliError: String?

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

    var pendingCoreRestart: Bool {
        guard !restartingCore, case .running = coreState, let baseline = coreRunningOrigins else {
            return false
        }
        let folderChanged = SharedFolder.allCases.contains {
            $0.mountedInCore && origins.customURL(for: $0) != baseline.customURL(for: $0)
        }
        let serialChanged: Bool =
            if let serialBaseline = coreRunningSerialPorts {
                serialPortConfigurations != serialBaseline
            } else {
                false
            }
        return folderChanged || serialChanged
    }

    var pendingAppRestarts: [String] {
        guard !restartingCore else { return [] }
        return installedApps.compactMap { app in
            guard app.state == .running,
                !restartingApps.contains(app.slug)
            else {
                return nil
            }
            let folderAffected: Bool =
                if let baseline = appRunningOrigins[app.slug] {
                    app.sharedFolders.contains {
                        origins.customURL(for: $0) != baseline.customURL(for: $0)
                    }
                } else {
                    false
                }
            let serialAffected: Bool =
                if app.usesUART, let baseline = appRunningSerialPorts[app.slug] {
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
        let coreIsTransitional: Bool =
            switch coreState {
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
                let id = String(stripped.dropFirst("usbmodem".count)).trimmingCharacters(
                    in: CharacterSet(charactersIn: "-_"))
                friendly = id.isEmpty ? "USB Modem" : "USB Modem (\(id))"
            } else if stripped.hasPrefix("SLAB_USBtoUART") {
                let suffix = String(stripped.dropFirst("SLAB_USBtoUART".count)).trimmingCharacters(
                    in: CharacterSet(charactersIn: "-_"))
                friendly = suffix.isEmpty ? "Silicon Labs USB-to-UART" : "Silicon Labs USB-to-UART (\(suffix))"
            } else if stripped.hasPrefix("wchusbserial") {
                let id = String(stripped.dropFirst("wchusbserial".count)).trimmingCharacters(
                    in: CharacterSet(charactersIn: "-_"))
                friendly = id.isEmpty ? "CH340 USB Serial" : "CH340 USB Serial (\(id))"
            } else {
                friendly =
                    stripped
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

}
