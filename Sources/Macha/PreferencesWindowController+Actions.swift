import AppKit
import MachaCore
import UniformTypeIdentifiers

extension PreferencesWindowController {
    func refreshUI() {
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
        refreshCLISection()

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

    @objc func folderSelectionChanged(_ sender: NSPopUpButton) {
        let folders = Self.displayedFolders
        guard folders.indices.contains(sender.tag) else { return }
        let folder = folders[sender.tag]
        guard let selectedTag = sender.selectedItem?.tag,
            let choice = MenuItemTag(rawValue: selectedTag)
        else {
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
        let grid = NSGridView(
            views: allPaths.enumerated().map { index, path in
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
            let firstFolderPopUp = rows[firstFolder]?.popUpButton
        {
            firstSerialPopUp.leadingAnchor.constraint(equalTo: firstFolderPopUp.leadingAnchor).isActive = true
        }
    }

    @objc func serialPortBaudRateChanged(_ sender: NSPopUpButton) {
        guard serialDeviceOrder.indices.contains(sender.tag),
            let rate = sender.selectedItem?.tag
        else {
            return
        }
        let path = serialDeviceOrder[sender.tag]
        setSerialPortBaudRate(rate > 0 ? UInt32(rate) : nil, for: path)
    }

    @objc func hostPowerControlChanged(_ sender: NSButton) {
        setAllowHostPowerControl(sender.state == .on)
    }

    @objc func bluetoothProxyChanged(_ sender: NSButton) {
        setBluetoothProxyEnabled(sender.state == .on)
    }

    func refreshCLISection() {
        switch cliInstallStatusProvider() {
        case .installed(let linkURL, _):
            cliActionButton.title = "Uninstall ha CLI"
            cliActionButton.isEnabled = true
            cliStatusLabel.stringValue = "Installed at \(linkURL.path)"
        case .installedElsewhere(let linkURL, _):
            cliActionButton.title = "Update ha CLI"
            cliActionButton.isEnabled = true
            cliStatusLabel.stringValue = "Linked to another copy of macHA at \(linkURL.path)"
        case .notInstalled:
            cliActionButton.title = "Install ha CLI…"
            cliActionButton.isEnabled = true
            cliStatusLabel.stringValue = "Not installed"
        case .conflict(let linkURL):
            cliActionButton.title = "Install ha CLI…"
            cliActionButton.isEnabled = false
            cliStatusLabel.stringValue = "\(linkURL.path) already exists and is not managed by macHA."
        case .unavailable:
            cliActionButton.title = "Install ha CLI…"
            cliActionButton.isEnabled = false
            cliStatusLabel.stringValue = "Available when running from macHA.app."
        }

        if let cliError {
            cliErrorLabel.stringValue = cliError
            cliErrorLabel.isHidden = false
        } else {
            cliErrorLabel.stringValue = ""
            cliErrorLabel.isHidden = true
        }
    }

    @objc func triggerCLIAction() {
        cliError = nil
        do {
            if case .installed = cliInstallStatusProvider() {
                try uninstallCLIAction()
            } else {
                try installCLIAction()
            }
        } catch {
            cliError = error.localizedDescription
        }
        refreshUI()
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

    static func presentOpenPanel(for folder: SharedFolder, currentURL: URL) -> URL? {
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
