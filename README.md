# macHA

**macHA** (*macOS Home Assistant*) is a Home Assistant–compatible Supervisor for macOS that lets you run Home Assistant Core and compatible Supervisor apps natively on Apple silicon Macs.

macHA runs Home Assistant Core and each app in lightweight, isolated Linux virtual machines using Apple's [`containerization`](https://github.com/apple/containerization) framework directly—no Docker Desktop or `container` CLI is required for standard pre-built images.

## What's Supported

- **Home Assistant Core management**: Automatic or manual start, stop, restart, status tracking, and opening Home Assistant in your browser.
- **Networking & local discovery**: Automatic HTTP port forwarding on your local network, `.local` (Bonjour) hostname access, and mDNS query relaying for discovering LAN devices.
- **Supervisor Apps (Add-ons)**: Official and custom repositories, installing and managing apps in isolated Linux VMs, live logs, stats, boot/auto-update/watchdog policies, shared folders, TCP/UDP port forwarding, Ingress (including sidebar panels), and building local Dockerfile apps from source.
- **USB-serial port bridging (`uart` / `usb`)**: Bridging macOS USB-serial devices (such as Zigbee, Z-Wave, or Thread dongles) into Home Assistant Core and compatible apps (`uart`, `usb`, or serial `devices`) with configurable host baud rates, USB device metadata, stable device aliases, and automatic reconnect after unplug/re-plug.
- **Bluetooth Low Energy (BLE) Proxy**: Optionally share your Mac's built-in Bluetooth radio with Home Assistant via a built-in ESPHome Bluetooth Proxy (`_esphomelib._tcp.local.`) exposed strictly over the private VM link. Enable it in **Preferences…** to discover and read BLE sensors (BTHome, RuuviTag, SwitchBot, Xiaomi, iBeacon, etc.) without a USB dongle. See [Bluetooth Proxy Design](docs/bluetooth-proxy.md) for details.
- **Backups & restores**: Creating, downloading, uploading, and restoring full and partial backups of Home Assistant Core, installed apps, and shared folders (`ssl`, `share`, `media`, `addons/local`, `addon_configs`), including encrypted archives.
- **External disks & storage mounts**: Discovering macOS-mounted external disks and configuring external disk or network mounts for `backup`, `media`, and `share` (`media` and `share` mount changes require restarting Core and affected apps).
- **Supervisor API & macOS integration**: Core checks/restarts, Supervisor logs, job tracking, and macOS-adapted time, host, network, and hardware info, plus Console.app log streaming.

## What's Not Supported

- **Hardware & device passthrough**: Direct raw USB (non-serial devices such as cameras, Bluetooth/SDR dongles, HID, or mass storage), GPIO, audio, video, and other raw device passthrough (not exposed to guest VMs by Apple's `containerization` runtime on macOS 26). USB-serial adapters are supported in Home Assistant Core and compatible apps via `virtio-console` byte-stream bridging rather than raw USB passthrough (see caveats below). macOS 27 introduces native USB passthrough in `Virtualization.framework` (`VZUSBPassthroughDevice` and `AccessoryAccess`), which macHA may adopt in the future—supporting it will require macOS 27+, the `com.apple.developer.accessory-access.usb` entitlement, Dock-app presentation for accessory permissions, and a USB-enabled Linux guest kernel.
- **Host-level & privileged apps**: Apps requiring host networking, Docker API access, privileged/full access, or non-ARM64 (`aarch64`) images.
- **HAOS, Docker, & host-control APIs**: Home Assistant OS management, Docker engine/registry management, host disk/service control, and modifying macOS network or NTP settings. Host reboot and shutdown are optional and disabled by default in **Preferences…**.
- **Full host networking, IPv6, & privileged ports**: No host networking, no IPv6 connectivity from Core, no SSDP or guest-to-LAN service advertisements, and no binding privileged host ports below `1024`.
- **Intel Macs**: Requires Apple silicon and macOS 26 or later.

## Requirements

- Apple silicon Mac running macOS 26 or later.
- Swift 6.2 or later and Xcode Command Line Tools.
- An Apple Development signing identity capable of the `com.apple.security.virtualization` entitlement.
- Internet access and sufficient disk space for the Linux kernel, guest runtime, and Home Assistant image (first launch downloads more than 1 GB).
- Optional: `docker`, `podman`, or `container` CLI if you want to build local Dockerfile-based apps from source.

## Building and Running

Build the release app bundle and launch it:

```sh
sh scripts/build-app.sh
open dist/macHA.app
```

The build script automatically selects a valid Apple Development signing identity when exactly one is available. If none or several are installed, list your identities with `security find-identity -v -p codesigning` and pass `CODE_SIGN_IDENTITY` explicitly:

```sh
CODE_SIGN_IDENTITY="Apple Development: ..." sh scripts/build-app.sh
```

The app must be signed with `com.apple.security.virtualization`.

On first launch, macHA downloads the Linux guest kernel, VM runtime, and official Home Assistant Core image, and prompts for macOS local network access.

## Running Tests

Run the Swift test suite with:

```sh
swift test
```

To run a specific test target:

```sh
swift test --filter MachaCoreTests
swift test --filter MachaTests
```

Optional end-to-end VM integration tests in `SupervisorAppVMIntegrationTests` are skipped by default unless their environment variables (such as `MACHA_FRESH_BOOT_TEST_DIR` or `MACHA_SUPERVISED_TEST_DIR`) are set to a disposable directory.

## Operation & Data

- **Data directory**: macHA stores its data under `~/Library/Application Support/macha/`. Core's persistent `/config` lives in `config`, SSL certificates in `ssl`, and temporary VM root files separately.
- **Logs**: Open Home Assistant Core logs from **Core > Logs**. Core, Supervisor, and app logs are captured with automatic rotation to limit disk usage, and live output also streams to Console.app via macOS Unified Logging. Logs may contain sensitive information.
- **Backups**: Encrypted backup creation and validation do not write plaintext contents to disk. Restoring Core stops and restarts Core (and restoring apps stops and restarts affected apps). Native restores may discard extended attributes and symbolic links; backups accept only relative links to existing files within their source. Shared-folder backups and restores operate on macHA's default data directory and do not follow custom `SharedFolderOrigins` overrides or external/network `media`/`share` mounts. Temporary cloud-transfer copies expire after 48 hours.
- **External disks & storage**: External disks mounted by macOS can be used for `backup`, `media`, or `share` mounts. Adding, changing, or removing `media` or `share` mounts requires restarting Home Assistant Core and any running apps that map those folders because Apple's `containerization` framework does not support hot-plugging disks or directory shares into running macOS VMs ([apple/containerization#944](https://github.com/apple/containerization/issues/944), [apple/containerization#767](https://github.com/apple/containerization/issues/767)). macHA flags pending restarts in Home Assistant Repairs and in the menu bar.
- **Serial ports**: Enable USB-serial adapters and set their baud rate in **Preferences…** to make them available to Home Assistant Core and compatible apps. Each adapter is used by one VM at a time—devices configured for an app are reserved for that app, while other enabled adapters are passed to Home Assistant Core automatically.
  - Baud rate is configured on macOS and cannot be changed dynamically from inside Home Assistant or an app. This works well for fixed-baud coordinators and bridges (such as Zigbee, Z-Wave, and Thread/Matter dongles), but is not suitable for tools that dynamically renegotiate baud rates or toggle modem control lines (such as firmware flashers).
  - Unplugging and re-plugging an already-bridged adapter reconnects automatically. Adding a *new* adapter to an already running VM requires restarting Home Assistant Core or the affected app.
- **Networking**: Home Assistant is exposed on the selected LAN interfaces, so rely on Home Assistant's authentication and your macOS firewall policy (macHA does not modify firewall settings). Network-address and hostname changes require restarting Core. Because macHA runs as an unprivileged user process, host port mappings cannot bind privileged ports below `1024` (such as `22`, `80`, or `443`); map container ports to unprivileged host ports instead (for example, map SSH `22/tcp` to host port `2222`).
- **Recovery & troubleshooting**: If startup fails, inspect **Core > Logs** and **Core > Show Error**, and check disk space, internet connectivity, code signing, the configured port, and the macOS firewall. If a Supervisor operation is interrupted, macHA may require a Mac restart and manual intervention before retrying—do not remove `config` or safety records to bypass recovery.

### Preferences

Open **Preferences…** from the macHA menu bar icon to configure:

- **Folders**: Map `/media`, `/share`, and `/backup` to custom host directories. Custom folders must be real directories owned by your user without group/world write permissions (`700` for `/ssl`). Changes require restarting Core or affected apps.
- **Serial Ports**: Choose a baud rate for detected USB-serial devices (shown with USB product/vendor metadata and refreshed live when adapters are plugged or unplugged) to bridge them into Home Assistant Core and compatible apps, or leave them **Disabled**. Changes require restarting Home Assistant Core or affected apps.
- **Bluetooth**: Optionally share this Mac's Bluetooth radio with Home Assistant as a native ESPHome Bluetooth Proxy for BLE advertisement scanning. Takes effect immediately without restarting Core.
- **Host power control**: Optionally allow Home Assistant to reboot and shut down your Mac. If enabled, configure macHA to launch on boot (for example, in Login Items) so Home Assistant remains available after a reboot.

If macOS Location Services permission has not been granted, a banner at the top of Preferences prompts you to allow access so Wi-Fi network names (SSIDs) can be exposed to Home Assistant. Once granted, the banner disappears.

#### Advanced (`defaults`)

Preferences are stored in the `app.macha.supervisor` domain. Keys marked *on launch* take effect after restarting macHA.

| Key | Default | Description |
| --- | --- | --- |
| `StartCoreAutomatically` | `true` | Automatically start Home Assistant Core when macHA launches (*on launch*). |
| `AllowHostPowerControl` | `false` | Advertise and allow `/host/reboot` and `/host/shutdown`. |
| `BluetoothProxyEnabled` | `false` | Expose this Mac's Bluetooth radio to Home Assistant as an ESPHome Bluetooth Proxy. |
| `LogMaxBytes` | `1048576` | Max bytes per captured Core, Supervisor, or app log file (`1`–`67108864`, *on launch*). |
| `LogGenerations` | `3` | Number of rotated log files (`1`–`100`; `LogMaxBytes × LogGenerations ≤ 67108864`, *on launch*). |
| `SharedFolderOrigins` | `{}` | Custom host folder overrides (`media`, `share`, `backup`, plus `ssl` and `app_configs` via `defaults`). |
| `SerialPortConfigurations` | `[]` | Enabled `/dev/cu.*` serial port mappings (`devicePath` and `baudRate`). |

```sh
defaults read app.macha.supervisor
defaults write app.macha.supervisor StartCoreAutomatically -bool false
defaults delete app.macha.supervisor <key> # restore a default
```

macHA's private state uses property lists. Older JSON state is not migrated; stop the old app and its guests and use a new data directory when switching formats. Home Assistant and app-owned JSON remains unchanged.

## Documentation

Detailed technical documentation is available in [`docs/`](docs/README.md):

- [Architecture](docs/architecture.md)
- [Caveats & Limitations](docs/caveats.md)
- [Data Layout, Security & Recovery](docs/data-security-and-recovery.md)
- [Development & Testing](docs/development.md)
- [Bluetooth Proxy Design](docs/bluetooth-proxy.md)

