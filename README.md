# macHA

**macHA** (*macOS Home Assistant*) is a Home Assistant–compatible Supervisor for macOS that lets you run Home Assistant Core and compatible Supervisor apps natively on Apple silicon Macs.

macHA runs Home Assistant Core and each app in lightweight, isolated Linux virtual machines using Apple's [`containerization`](https://github.com/apple/containerization) framework directly—no Docker Desktop or `container` CLI is required for standard pre-built images.

## What's Supported

- **Home Assistant Core management**: Automatic or manual start, stop, restart, status tracking, and opening Home Assistant in your browser.
- **Networking & local discovery**: Automatic HTTP port forwarding on your local network, `.local` (Bonjour) hostname access, and mDNS query relaying for discovering LAN devices.
- **Supervisor Apps (Add-ons)**: Official and custom repositories, installing and managing apps in isolated Linux VMs, live logs, stats, boot/auto-update/watchdog policies, shared folders, TCP/UDP port forwarding, Ingress (including sidebar panels), and building local Dockerfile apps from source.
- **Backups & restores**: Creating, downloading, uploading, and restoring Home Assistant Core and `ssl` backups, including encrypted archives.
- **External disks & storage mounts**: Discovering macOS-mounted external disks and configuring external disk or network mounts for `backup`, `media`, and `share` (`media` and `share` mount changes require restarting Core and affected apps).
- **Supervisor API & macOS integration**: Core checks/restarts, Supervisor logs, job tracking, and macOS-adapted time, host, network, and hardware info, plus Console.app log streaming.

## What's Not Supported

- **Hardware & device passthrough**: USB, serial/UART, GPIO, audio, video, and other direct device passthrough (not exposed to guest VMs by Apple's `containerization` runtime).
- **Host-level & privileged apps**: Apps requiring host networking, Docker API access, privileged/full access, or non-ARM64 (`aarch64`) images.
- **HAOS, Docker, & host-control APIs**: Home Assistant OS management, Docker engine/registry management, host disk/service control, and modifying macOS network or NTP settings. Host reboot and shutdown are optional and disabled by default in **Preferences…**.
- **App & shared-folder backups**: Backups currently cover Home Assistant Core and `ssl` only—app data, `share`, and `media` are not yet included.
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
- **Logs**: Core's `home-assistant.log` can be opened via **Core > Logs**. Captured Core stdout/stderr, Supervisor lifecycle logs (`logs/supervisor*.log`), and app logs (`logs/<app-slug>.log`) keep up to 3 rotating files of 1 MiB each by default. New container output and Home Assistant log entries also stream to macOS Unified Logging under subsystem `app.macha.supervisor` (categories `core-output` and `home-assistant`). Logs may contain sensitive information.
- **Backups**: Encrypted backup creation and validation do not write plaintext contents to disk. Restoring stops and restarts Core. Native restores may discard extended attributes and symbolic links; backups accept only relative links to existing files within their source. Temporary cloud-transfer copies expire after 48 hours.
- **External disks & storage**: External disks mounted by macOS can be used for `backup`, `media`, or `share` mounts. Adding, changing, or removing `media` or `share` mounts requires restarting Home Assistant Core and any running apps that map those folders because Apple's `containerization` framework does not support hot-plugging disks or directory shares into running macOS VMs ([apple/containerization#944](https://github.com/apple/containerization/issues/944), [apple/containerization#767](https://github.com/apple/containerization/issues/767)). macHA flags pending restarts in Home Assistant Repairs and in the menu bar.
- **Networking**: Home Assistant is exposed on the selected LAN interfaces, so rely on Home Assistant's authentication and your macOS firewall policy (macHA does not modify firewall settings). Network-address and hostname changes require restarting Core. Because macHA runs as an unprivileged user process, host port mappings cannot bind privileged ports below `1024` (such as `22`, `80`, or `443`); map container ports to unprivileged host ports instead (for example, map SSH `22/tcp` to host port `2222`).
- **Recovery & troubleshooting**: If startup fails, inspect **Core > Logs** and **Core > Show Error**, and check disk space, internet connectivity, code signing, the configured port, and the macOS firewall. If a Supervisor operation is interrupted, macHA may require a Mac restart and manual intervention before retrying—do not remove `config` or safety records to bypass recovery.

### Preferences

Open **Preferences…** from the macHA menu bar icon to configure custom host origin folders for `/media`, `/share`, and `/backup`, reset them to their defaults under `~/Library/Application Support/macha/`, or allow Home Assistant to reboot and shut down your Mac. Custom folders must be real directories owned by your user without group/world write permissions (and owner-only `700` permissions for `/ssl`). Restart Core or affected apps for updated folder mappings to take effect. If you enable host reboot and shutdown, ensure macHA is configured to launch on boot (for example, in Login Items), otherwise rebooting will make Home Assistant unavailable until you log in and open macHA manually.

Preferences are stored in the `app.macha.supervisor` domain (`StartCoreAutomatically`, `LogMaxBytes`, and `LogGenerations` are read on launch):

```sh
defaults read app.macha.supervisor
defaults write app.macha.supervisor StartCoreAutomatically -bool false
defaults write app.macha.supervisor AllowHostPowerControl -bool true
defaults write app.macha.supervisor LogMaxBytes -int 1048576
defaults write app.macha.supervisor LogGenerations -int 3
```

- `StartCoreAutomatically` defaults to `true`.
- `AllowHostPowerControl` defaults to `false`. When enabled, Home Assistant can trigger `/host/reboot` and `/host/shutdown` (and macHA advertises `reboot` and `shutdown` in `/host/info` and `/info` features).
- `LogMaxBytes` accepts `1`–`67108864` bytes and `LogGenerations` accepts `1`–`100` files (their product must not exceed `67108864` bytes). These limits apply to captured Core, Supervisor, and app logs, not Home Assistant's own log.
- `SharedFolderOrigins` stores custom folder overrides keyed by `media`, `share`, `backup`, and (via `defaults`) `ssl` and `app_configs`.
- Use `defaults delete app.macha.supervisor <key>` to restore a default.

macHA's private state uses property lists. Older JSON state is not migrated; stop the old app and its guests and use a new data directory when switching formats. Home Assistant and app-owned JSON remains unchanged.
