# Caveats & Limitations

Because macHA runs Home Assistant Core and Supervisor apps inside unprivileged macOS-hosted Linux VMs via Apple's `containerization` framework rather than on Home Assistant OS (HAOS) + Docker, several architectural constraints and platform differences apply.

## Platform & Signing Requirements

- **Apple silicon & macOS 26+ only**: Intel Macs and macOS versions earlier than 26 are not supported (`Package.swift` targets `.macOS(.v26)` and apps must support `aarch64`).
- **Virtualization entitlement required**: The app binary must be signed with `com.apple.security.virtualization` (`Support/entitlements.plist`). Pre-built GitHub Releases are ad-hoc signed (`CODE_SIGN_IDENTITY="-"`) and require clearing Gatekeeper quarantine on first launch; local builds via `scripts/build-app.sh` default to an Apple Development identity (or accept `CODE_SIGN_IDENTITY="-"`). Unsigned builds cannot boot VMs.
- **First-launch download footprint**: First launch downloads the Kata arm64 Linux kernel, Apple's `vminit` filesystem, and the official Home Assistant Core image (over 1 GB total).

## Hardware & Device Passthrough

- **No raw USB, GPIO, raw ALSA/hardware audio, video, or Bluetooth controller passthrough**: Apple's `containerization` runtime on macOS 26 does not expose raw USB, PCI, GPIO, V4L2 video, hardware ALSA, or Bluetooth HCI devices to guest VMs.
  - Built-in Mac Bluetooth is exposed to Home Assistant Core via a native Swift ESPHome Bluetooth Proxy (`CoreBluetooth` → ESPHome Native API) rather than raw HCI/D-Bus passthrough; see [Bluetooth Proxy Design](bluetooth-proxy.md).
  - Host audio playback and microphone capture for Supervisor apps declaring `audio: true` are bridged via a native PulseAudio Unix socket (`PulseAudioBridge` → CoreAudio) with device enumeration at `/hardware/audio`.
  - Native external USB passthrough (`VZUSBPassthroughDevice` + `AccessoryAccess`) arrives in macOS 27 and would require macOS 27+, the `com.apple.developer.accessory-access.usb` entitlement, Dock-app presentation for accessory permissions, and a USB-enabled guest kernel.

### USB-Serial Bridging Caveats (`uart` / `usb`)
USB-serial adapters (Zigbee, Z-Wave, Thread/Matter dongles) are bridged as raw byte streams over `virtio-console` (`/dev/hvcN`) rather than raw USB:

- **Fixed host baud rate**: Baud rate is configured in macHA **Preferences…** on macOS and cannot be changed dynamically from inside Home Assistant or an app. This works well for fixed-baud coordinators/bridges, but **not** for tools that dynamically renegotiate baud rates or toggle modem control lines (DTR/RTS), such as firmware flashers.
- **Single-VM exclusivity**: Each `/dev/cu.*` device can only be claimed by one VM at a time (`SerialPortRegistry`). Devices configured in an app's options are reserved for that app; remaining enabled adapters are passed to Core.
- **Hot-plug vs. new devices**: Unplugging and re-plugging an *already-bridged* adapter reconnects automatically. Adding a *newly enabled* adapter to an already running VM requires restarting Home Assistant Core or the affected app.

## Networking & Local Discovery

- **No `host_network` mode**: Every VM runs on a private `vmnet` subnet behind NAT; host networking is not supported for Core or apps.
- **No IPv6 inside Core**: Guest VMs receive IPv4 `vmnet` addresses only. (`MDNSRelay` can listen for IPv6 mDNS responses on the LAN, but Core itself has no IPv6 connectivity.)
- **Limited multicast/discovery**: `MDNSRelay` forwards mDNS queries from Core to active `en*` LAN interfaces and relays LAN mDNS responses back to Core. **SSDP** and **guest-to-LAN mDNS service advertisements** are not relayed.
- **No privileged host ports (`< 1024`)**: macHA runs as an unprivileged user process and cannot bind host ports below `1024` (e.g., `22`, `80`, `443`). Map container ports to unprivileged host ports instead (for example, map SSH `22/tcp` to host port `2222`).
- **Firewall & LAN exposure**: `PortForwarder` binds to `127.0.0.1` and active `en*` LAN interfaces. macHA does not modify macOS firewall settings; rely on Home Assistant authentication and your macOS firewall policy.
- **Restarts for network changes**: Changing Home Assistant's network address or hostname requires restarting Core.

## Storage, Shared Folders & Mounts

- **No VM hot-plugging of mounts**: Apple's `containerization` framework does not support hot-plugging virtiofs directory shares or block devices into running VMs ([apple/containerization#944](https://github.com/apple/containerization/issues/944), [apple/containerization#767](https://github.com/apple/containerization/issues/767)).
  - Adding, changing, or removing `media` or `share` mounts (external disks, CIFS, or NFS) requires restarting Core and any running apps that map those folders. macHA flags pending restarts in Home Assistant Repairs and in the menu bar.
  - Changing custom folder origins (`SharedFolderOrigins`) in **Preferences…** also requires restarting Core or affected apps.
- **Strict host folder validation**: Custom shared folder origins must be absolute paths to existing, real (non-symlink) directories owned by your user, readable/writable, and without group or world write permissions (`0700` strictly required for `/ssl`).
- **CIFS/NFS details**: CIFS mounts support SMB versions `2.0`, `2.1`, `3.0`, and `3.1.1` via `/sbin/mount_smbfs`; NFS mounts use `/sbin/mount_nfs`. Backup mounts cannot be read-only.

## Supervisor App (Add-on) Compatibility

`SupervisorAppDefinition` classifies app manifest capabilities into three tiers:

| Tier | Capabilities | Behavior in macHA |
| --- | --- | --- |
| **Supported** | `aarch64` images, `hassio_api`, `hassio_role`, `homeassistant_api`, `auth_api`, `ingress`, `ingress_stream`, `services`, `discovery`, `ports` (host ports ≥ 1024), `map` (`config`, `ssl`, `addons`, `backup`, `share`, `media`, `addon_config`, `all_addon_configs`, `homeassistant_config`), `audio`, `uart`, `stdin`, `tmpfs`, `ulimits`, `realtime` (best-effort), `boot`, `watchdog`, local `Dockerfile` builds | Fully supported within isolated app VMs. `audio` bridges CoreAudio playback and microphone capture over `/run/audio/pulse.sock` (with `/etc/asound.conf` ALSA fallback). `realtime` grants `CAP_SYS_NICE` and raises `RLIMIT_RTPRIO` / `RLIMIT_MEMLOCK` for compatibility (`sched_setscheduler` / `mlock`), but macOS schedules VM vCPU threads as normal user-space threads so hard real-time guarantees do not apply. |
| **Degraded (allowed with warning)** | `host_dbus`, `usb`, Linux serial device paths in `devices` (e.g., `/dev/ttyUSB*`, `/dev/ttyACM*`) | App is allowed to install and run, but the unavailable macOS capability is omitted and logged as degraded. Serial devices work when configured via macHA's USB-serial bridge. |
| **Rejected (unsupported)** | Non-`aarch64` images, `host_network`, `host_pid`, `host_ipc`, `host_uts`, `full_access`, `docker_api`, `privileged` (non-empty), `video`, `gpio`, `devicetree`, `kernel_modules`, `udev`, non-serial `devices`, SBC-specific `machine` requirements | Installation is rejected with an unsupported-capability error. |

- **Local Dockerfile builds**: Apps without a pre-built `image` field require `docker`, `podman`, or Apple's `container` CLI to be installed on the Mac.
- **Per-app resource limits**: App VMs are currently provisioned with a fixed 2 vCPUs and 512 MiB RAM (+ VM overhead); Core gets 4 vCPUs and 1 GiB RAM (+ VM overhead).

## Backups & Restores

- **Shared-folder backup scope**: Shared-folder backups and restores operate on macHA's **default data directory** (`~/Library/Application Support/macha/`). They do **not** follow custom `SharedFolderOrigins` overrides or external/network `media` and `share` mounts.
- **Symlinks & extended attributes**: Backups accept only relative symbolic links pointing to existing files within their source tree. Native restores may discard macOS extended attributes (`xattrs`) and symbolic links.
- **Encrypted archives**: `SecureTarV3` encrypted backup creation and validation stream directly without writing plaintext contents to disk.
- **Service interruption during restore**: Restoring Core stops and restarts Core; restoring apps stops and restarts affected apps.
- **Cloud-transfer retention**: Temporary cloud-transfer backup copies expire after 48 hours.

## Unsupported HAOS, Docker & Host-Control APIs

`SupervisorPlatformPluginsEndpoint` handles standard Supervisor plugin namespaces with macOS-appropriate responses:

- **HAOS (`/os/*`)**: `os/update` instructs updating via macOS System Settings; `os/config`, `os/datadisk`, `os/boot-slot`, and `os/boards` return `400` (unsupported on macOS).
- **Docker (`/docker/*`)**: `/docker/info` reports `"version": "not installed"` and `"storage": "containerization"`. Registry management and engine/storage-driver mutations are rejected.
- **Supervisor plugins (`/dns/*`, `/audio/*`, `/cli/*`, `/multicast/*`, `/observer/*`, `/app/*`)**: Info/stats endpoints return empty/macOS-adapted metadata where expected by Core; mutation/control actions return `400` (or `404` for the unbundled standalone `/app/*` panel). Host macOS audio devices are enumerated via `/hardware/audio` and bridged directly to apps declaring `audio: true` via `PulseAudioBridge`.
- **Host network & NTP mutations**: macHA exposes host network/time info (including Wi-Fi SSID if Location Services is granted), but does not modify macOS network interfaces or NTP settings.
- **Host power control**: `/host/reboot` and `/host/shutdown` are **disabled by default**. Enable them in **Preferences…** (`AllowHostPowerControl`) and add macHA to macOS Login Items if you want Home Assistant to come back up after a reboot.
