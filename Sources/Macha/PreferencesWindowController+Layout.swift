import AppKit
import MachaCore

extension PreferencesWindowController {
    func buildUI() {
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

        let grid = NSGridView(
            views: Self.displayedFolders.enumerated().map { index, folder in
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

        let checkboxTitleInset =
            hostPowerCheckbox.cell?.titleRect(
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
            bluetoothPermissionButton,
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
            bluetoothPermissionBanner,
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
            wifiLocationButton,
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
            microphonePermissionButton,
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
            serialRefreshImageView.centerYAnchor.constraint(equalTo: serialRefreshButton.centerYAnchor),
        ])

        let serialHeaderRow = NSStackView(views: [serialTitleLabel, serialRefreshButton])
        serialHeaderRow.orientation = .horizontal
        serialHeaderRow.alignment = .centerY
        serialHeaderRow.spacing = 8

        let serialSubtitleLabel = NSTextField(
            wrappingLabelWithString:
                "Choose a baud rate to share a serial device with Home Assistant and apps. Changes take effect after restarting."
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

        let cliSeparator = NSBox()
        cliSeparator.boxType = .separator

        let cliTitleLabel = NSTextField(labelWithString: "Command Line Tool")
        cliTitleLabel.font = .boldSystemFont(ofSize: 13)

        let cliSubtitleLabel = NSTextField(
            wrappingLabelWithString:
                "Install the ha command in /usr/local/bin to control Home Assistant from Terminal."
        )
        cliSubtitleLabel.font = .systemFont(ofSize: 11)
        cliSubtitleLabel.textColor = .secondaryLabelColor

        cliActionButton.target = self
        cliActionButton.action = #selector(triggerCLIAction)
        cliActionButton.setContentHuggingPriority(.required, for: .horizontal)

        cliStatusLabel.font = .systemFont(ofSize: 11)
        cliStatusLabel.textColor = .secondaryLabelColor
        cliStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let cliActionRow = NSStackView(views: [cliActionButton, cliStatusLabel])
        cliActionRow.orientation = .horizontal
        cliActionRow.alignment = .centerY
        cliActionRow.spacing = 10

        cliErrorLabel.font = .systemFont(ofSize: 11)
        cliErrorLabel.textColor = .systemRed
        cliErrorLabel.isHidden = true

        let cliStack = NSStackView(views: [cliTitleLabel, cliSubtitleLabel, cliActionRow, cliErrorLabel])
        cliStack.orientation = .vertical
        cliStack.alignment = .leading
        cliStack.spacing = 6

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
            cliSeparator,
            cliStack,
            restartSeparator,
            noticeStack,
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
            cliSeparator.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            cliStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            cliSubtitleLabel.widthAnchor.constraint(equalTo: cliStack.widthAnchor),
            cliActionRow.widthAnchor.constraint(equalTo: cliStack.widthAnchor),
            cliErrorLabel.widthAnchor.constraint(equalTo: cliStack.widthAnchor),
            restartSeparator.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            noticeStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            restartButton.widthAnchor.constraint(equalTo: noticeStack.widthAnchor),
            restartNoticeLabel.widthAnchor.constraint(equalTo: noticeStack.widthAnchor),
            restartSpinner.leadingAnchor.constraint(equalTo: restartButton.leadingAnchor, constant: 10),
            restartSpinner.centerYAnchor.constraint(equalTo: restartButton.centerYAnchor),
        ]
        if let bannerContentView = wifiLocationBanner.contentView {
            constraints.append(contentsOf: [
                wifiBannerRow.topAnchor.constraint(equalTo: bannerContentView.topAnchor, constant: 10),
                wifiBannerRow.bottomAnchor.constraint(equalTo: bannerContentView.bottomAnchor, constant: -10),
                wifiBannerRow.leadingAnchor.constraint(equalTo: bannerContentView.leadingAnchor, constant: 12),
                wifiBannerRow.trailingAnchor.constraint(equalTo: bannerContentView.trailingAnchor, constant: -12),
            ])
        }
        if let btBannerContentView = bluetoothPermissionBanner.contentView {
            constraints.append(contentsOf: [
                btBannerRow.topAnchor.constraint(equalTo: btBannerContentView.topAnchor, constant: 10),
                btBannerRow.bottomAnchor.constraint(equalTo: btBannerContentView.bottomAnchor, constant: -10),
                btBannerRow.leadingAnchor.constraint(equalTo: btBannerContentView.leadingAnchor, constant: 12),
                btBannerRow.trailingAnchor.constraint(equalTo: btBannerContentView.trailingAnchor, constant: -12),
            ])
        }
        if let micBannerContentView = microphonePermissionBanner.contentView {
            constraints.append(contentsOf: [
                micBannerRow.topAnchor.constraint(equalTo: micBannerContentView.topAnchor, constant: 10),
                micBannerRow.bottomAnchor.constraint(equalTo: micBannerContentView.bottomAnchor, constant: -10),
                micBannerRow.leadingAnchor.constraint(equalTo: micBannerContentView.leadingAnchor, constant: 12),
                micBannerRow.trailingAnchor.constraint(equalTo: micBannerContentView.trailingAnchor, constant: -12),
            ])
        }
        NSLayoutConstraint.activate(constraints)
    }

}
