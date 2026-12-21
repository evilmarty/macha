# macHA

**macHA** (*macOS Home Assistant*) is a Home Assistant–compatible Supervisor for macOS that lets you run Home Assistant Core and compatible Supervisor apps natively on Apple silicon Macs.

macHA runs Home Assistant Core and each app in lightweight, isolated Linux virtual machines using Apple's [`containerization`](https://github.com/apple/containerization) framework directly—no Docker Desktop or `container` CLI is required for standard pre-built images.

## What's Supported

- **Home Assistant Core management**: Automatic or manual start, stop, restart, status tracking, and opening Home Assistant in your browser.
- **Networking & local discovery**: Automatic HTTP port forwarding on your local network, `.local` (Bonjour) hostname access, and mDNS query relaying for discovering LAN devices.
- **Supervisor Apps (Add-ons)**: Official and custom repositories, installing and managing apps in isolated Linux VMs, live logs, stats, boot/auto-update/watchdog policies, shared folders, TCP/UDP port forwarding, Ingress (including sidebar panels), and building local Dockerfile apps from source.
- **USB-serial port bridging (`uart` / `usb`)**: Bridging macOS USB-serial devices (such as Zigbee, Z-Wave, or Thread dongles) into Home Assistant Core and compatible apps (`uart`, `usb`, or serial `devices`) with configurable host baud rates, USB device metadata, stable device aliases, and automatic reconnect after unplug/re-plug.
- **Host audio (`audio`)**: Bridging macOS CoreAudio playback and microphone capture into Supervisor apps declaring `audio: true` via a native PulseAudio socket (`/run/audio/pulse.sock` + ALSA `asound.conf`), with host audio device discovery via `/hardware/audio` and per-app `audio_input` / `audio_output` selection.
- **Bluetooth Low Energy (BLE) Proxy**: Optionally share your Mac's built-in Bluetooth radio with Home Assistant via a built-in ESPHome Bluetooth Proxy (`_esphomelib._tcp.local.`) exposed strictly over the private VM link. Enable it in **Preferences…** to discover and read BLE sensors (BTHome, RuuviTag, SwitchBot, Xiaomi, iBeacon, etc.) and control active GATT devices without a USB dongle. See [Bluetooth Proxy Design](docs/bluetooth-proxy.md) for details.
- **Backups & restores**: Creating, downloading, uploading, and restoring full and partial backups of Home Assistant Core, installed apps, and shared folders (`ssl`, `share`, `media`, `addons/local`, `addon_configs`), including encrypted archives.
- **External disks & storage mounts**: Discovering macOS-mounted external disks and configuring external disk or network mounts for `backup`, `media`, and `share` (`media` and `share` mount changes require restarting Core and affected apps).
- **Supervisor API, updates, & macOS integration**: Core checks/restarts, Supervisor logs, job tracking, built-in macHA update checks and verified self-updates (via **Check for Updates…** in the menu bar or `POST /supervisor/update`), macOS-adapted time, host, network, and hardware info, plus Console.app log streaming.

## What's Not Supported

- **Hardware & device passthrough**: Direct raw USB (non-serial devices such as cameras, Bluetooth/SDR dongles, HID, or mass storage), GPIO, raw ALSA/hardware audio, video, and other raw device passthrough (not exposed to guest VMs by Apple's `containerization` runtime on macOS 26). USB-serial adapters are supported via `virtio-console` byte-stream bridging, and Supervisor apps declaring `audio: true` are supported via macHA's PulseAudio bridge (see caveats below). macOS 27 introduces native USB passthrough in `Virtualization.framework` (`VZUSBPassthroughDevice` and `AccessoryAccess`), which macHA may adopt in the future—supporting it will require macOS 27+, the `com.apple.developer.accessory-access.usb` entitlement, Dock-app presentation for accessory permissions, and a USB-enabled Linux guest kernel.
- **Host-level & privileged apps**: Apps requiring host networking, Docker API access, privileged/full access, or non-ARM64 (`aarch64`) images.
- **HAOS, Docker, & host-control APIs**: Home Assistant OS management, Docker engine/registry management, host disk/service control, and modifying macOS network or NTP settings. Host reboot and shutdown are optional and disabled by default in **Preferences…**.
- **Full host networking, IPv6, & privileged ports**: No host networking, no IPv6 connectivity from Core, no SSDP or guest-to-LAN service advertisements, and no binding privileged host ports below `1024`.
- **Intel Macs**: Requires Apple silicon and macOS 26 or later.

## Requirements

- Apple silicon Mac running macOS 26 or later.
- Internet access and sufficient disk space for the Linux kernel, guest runtime, and Home Assistant image (first launch downloads more than 1 GB).
- Optional: `docker`, `podman`, or `container` CLI if you want to build local Dockerfile-based apps from source.
- **Building from source only**: Swift 6.2 or later, Xcode Command Line Tools, and an Apple Development signing identity (or ad-hoc signing `-`) capable of the `com.apple.security.virtualization` entitlement.

## Download & Install

Pre-built releases are published on the [GitHub Releases](https://github.com/evilmarty/macha/releases/latest) page as `macHA-<version>.zip`:

1. Download the latest `macHA-<version>.zip` archive from [GitHub Releases](https://github.com/evilmarty/macha/releases/latest).
2. Unzip the archive and move `macHA.app` into `/Applications` (running from `/Applications` avoids macOS App Translocation and enables automatic in-app updates).
3. Because pre-built releases are ad-hoc signed rather than notarized with an Apple Developer ID, macOS Gatekeeper may block the first launch. Clear the quarantine attribute or allow it in **System Settings > Privacy & Security**, then open the app:

```sh
xattr -dr com.apple.quarantine /Applications/macHA.app
open /Applications/macHA.app
```

On first launch, macHA downloads the Linux guest kernel, VM runtime, and official Home Assistant Core image, and prompts for macOS local network access.

### Updating macHA

macHA checks GitHub Releases automatically (every 6 hours) and on demand via **Check for Updates…** in the menu bar, or through Home Assistant's Supervisor update flow (`POST /supervisor/update`). Updates verify the release archive's SHA-256 checksum and code-signing identity before replacing `macHA.app` and relaunching.

## Building from Source

Build the release app bundle and launch it:

```sh
sh scripts/build-app.sh
open dist/macHA.app
```

The build script automatically selects a valid Apple Development signing identity when exactly one is available. If none or several are installed, list your identities with `security find-identity -v -p codesigning` and pass `CODE_SIGN_IDENTITY` explicitly (or pass `CODE_SIGN_IDENTITY="-"` for an ad-hoc signed local build):

```sh
CODE_SIGN_IDENTITY="Apple Development: ..." sh scripts/build-app.sh
```

The app must be signed with `com.apple.security.virtualization`.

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
- **Logs**: Open Supervisor logs from **Logs** and Home Assistant Core logs from **Core > Logs**. Core, Supervisor, and app logs are captured with automatic rotation to limit disk usage, and live output also streams to Console.app via macOS Unified Logging. Logs may contain sensitive information.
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
- **Bluetooth**: Optionally share this Mac's Bluetooth radio with Home Assistant as a native ESPHome Bluetooth Proxy for BLE advertisement scanning and active GATT connections, with live connection status shown in Preferences. Takes effect immediately without restarting Core.
- **Host power control**: Optionally allow Home Assistant to reboot and shut down your Mac. If enabled, configure macHA to launch on boot (for example, in Login Items) so Home Assistant remains available after a reboot.

If macOS Location Services or Microphone permission has not been granted, banners at the top of Preferences prompt you to allow access so Wi-Fi network names (SSIDs) or microphone capture for audio apps can be used in Home Assistant. Once granted, each banner disappears.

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

## Documentation

Detailed technical documentation is available in [`docs/`](docs/README.md):

- [Architecture](docs/architecture.md)
- [Bluetooth Proxy](docs/bluetooth-proxy.md)
- [Caveats & Limitations](docs/caveats.md)
- [Data Layout, Security & Recovery](docs/data-security-and-recovery.md)
- [Development & Testing](docs/development.md)

