# Architecture

macHA runs Home Assistant Core and compatible Supervisor apps (add-ons) natively on Apple silicon Macs by embedding Apple's [`containerization`](https://github.com/apple/containerization) framework directly inside a macOS menu bar application. No Docker daemon or external container CLI is required for pre-built OCI images.

## System Overview

```mermaid
flowchart TB
    subgraph Host["macOS Host (macHA.app — LSUIElement)"]
        UI["Macha (AppKit Menu Bar & Preferences)"]
        Sup["Supervisor (@MainActor lifecycle state)"]
        RT["MachaRuntime (actor)"]
        Session["SupervisorRuntimeSession (actor)"]
        Router["SupervisorRouter (V1 & /v2 API)"]
        CoreTransport["SupervisorHTTPTransport<br/>(private Unix socket)"]
        AppGW["SupervisorAppGateway<br/>(per-app TCP + Unix socket)"]
        Ingress["SupervisorIngress<br/>(HTTP / WS / upload proxy)"]
        Fwd["PortForwarder (TCP/UDP + Bonjour)"]
        MDNS["MDNSRelay (IPv4/IPv6 mDNS)"]
        BT["BluetoothProxyService<br/>(CoreBluetooth → ESPHome API)"]
        Audio["PulseAudioBridge<br/>(CoreAudio ↔ /run/audio/pulse.sock)"]
        Serial["SerialPortBridge<br/>(virtio-console ↔ /dev/cu.*)"]
        Backup["Backup & Restore Pipeline<br/>(CBackupArchive + SecureTarV3)"]

        UI --> Sup --> RT
        RT --> Session
        Session --> Router
        Session --> CoreTransport --> Router
        Session --> AppGW --> Router
        Router --> Ingress
        RT --> Fwd
        RT --> MDNS
        RT --> BT
        RT --> Serial
        Session --> Audio
        Session --> Backup
    end

    subgraph VMs["Linux Guest VMs (Apple containerization / Virtualization.framework)"]
        CoreVM["Home Assistant Core VM<br/>4 vCPU · 1 GiB RAM<br/>ghcr.io/home-assistant/home-assistant:stable"]
        AppVM["Supervisor App VM (per app)<br/>2 vCPU · 512 MiB RAM<br/>aarch64 OCI image"]
    end

    CoreTransport <-- "/tmp/macha-supervisor.sock (into)" --> CoreVM
    Session <-- "/tmp/macha-core.sock (outOf)" --> CoreVM
    AppGW <-- "vmnet TCP + /run/supervisor.sock" --> AppVM
    Ingress <-- "vmnet HTTP/WS" --> AppVM
    Fwd <-- "vmnet TCP/UDP" --> CoreVM
    Fwd <-- "vmnet TCP/UDP" --> AppVM
    MDNS <-- "vmnet multicast" --> CoreVM
    BT <-- "vmnet TCP (gateway:6053)" --> CoreVM
    Audio <-- "/run/audio/pulse.sock" --> AppVM
    Serial <-- "/dev/hvcN bind mounts" --> CoreVM
    Serial <-- "/dev/hvcN bind mounts" --> AppVM
```

## Targets & Module Layout

`Package.swift` defines four production targets and two test targets:

| Target | Role |
| --- | --- |
| `Macha` | Executable macOS menu bar app (`LSUIElement = true`). Owns `AppDelegate`, status bar icon/menu, `PreferencesWindowController`, and permission controllers (`WiFiLocationPermissionController`, `BluetoothPermissionController`, `MicrophonePermissionController`). |
| `MachaCLI` | Executable `ha` launcher bundled at `macHA.app/Contents/MacOS/ha`. Resolves `macHA`'s active private Supervisor Unix socket (`SupervisorCLISocket`) and hands off via `execve` to the bundled upstream `home-assistant/cli` binary at `macHA.app/Contents/Helpers/ha-cli`. |
| `MachaCore` | Core library containing the VM runtime, Supervisor HTTP server and endpoints, app lifecycle manager, networking/discovery relays, ESPHome Bluetooth proxy, PulseAudio host audio bridge, USB-serial bridge, storage/mount management, backup/restore engine, CLI socket/installer helpers, and macHA self-updater. |
| `CBackupArchive` | Small C helper bridging `libarchive`, `zlib`, and ICU (`icucore`) for streaming tar/gzip archive creation/extraction and Unicode case-folding/combining-class normalization. |
| `MachaCoreTests` | Unit and opt-in VM integration tests for `MachaCore`. |
| `MachaTests` | Menu bar and UI state tests for `Macha`. |

## Guest VM Abstraction

Shared VM infrastructure sits behind a small internal interface in `GuestRuntime.swift`, keeping Core and app policy/lifecycle orchestration separate from `containerization` mechanics:

- **`GuestRuntimeModule` / `GuestRuntimeGuest`**: Protocol boundary for preparing, creating, starting, waiting on, addressing, and stopping a Linux VM from a validated `GuestSpecification`.
- **`ContainerGuestRuntime`**: Concrete implementation backed by Apple's `Containerization` (`ImageStore`, `SnapshotManager`, `LinuxContainer`, `VmnetNetwork`).
  - **Artifacts (`GuestArtifacts.swift`)**: On first launch, macHA downloads and SHA-256-verifies an arm64 Linux kernel from Kata Containers (`vmlinux-6.18.56-208-debug`) and pulls Apple's `vminit` image (`ghcr.io/apple/containerization/vminit:0.60.1`) to create a read-only ext4 init filesystem.
  - **Root filesystems**: OCI images are unpacked via `SnapshotManager` and cloned per run into ephemeral `.ext4` files under the runs directory.
  - **Resource defaults**:
    - Home Assistant Core VM: **4 vCPUs**, **1 GiB RAM** (plus `VMResources.guestMemoryOverhead`).
    - Each Supervisor App VM: **2 vCPUs**, **512 MiB RAM** (plus `VMResources.guestMemoryOverhead`).
  - **Network isolation**: During sensitive setup phases (e.g., initial Supervisor setup), a guest can be booted with `IsolatedGuestInterface`, which attaches its virtio NIC to a local `socketpair` that discards all packets rather than joining `vmnet`.
  - **Mount validation**: `GuestSpecification.validate()` enforces strict path, identifier, environment, and mount rules (allowing nested `.share` mounts such as `/media` + `/media/<mount>` while rejecting overlapping or malformed targets).

## Supervisor Control Plane

### Session & Lifecycle Separation
- **`Supervisor`** (`@MainActor`) exposes observable state (`CoreState`, `installedApps`, `coreUpdateVersion`, `coreRestartRequired`, `activeProgress`) to the AppKit UI and coordinates start/stop/restart/shutdown (with a 30-second shutdown timeout).
- **`MachaRuntime`** (`actor`) holds the exclusive `macha.lock` file lock on the data directory, manages Core's VM lifecycle, port forwarding, mDNS relay, and update checks.
- **`SupervisorRuntimeSession`** (`actor`) owns the Supervisor HTTP listener, job store, app runtime, backup/restore services, mounts, and Ingress independently of the Core VM. This allows operations like a Core restart or restore to stop and restart Core without interrupting the Supervisor API or in-flight jobs.

### Transport & Routing
- **`SupervisorHTTPTransport`** (built on SwiftNIO: `NIOCore`, `NIOHTTP1`, `NIOPosix`, `NIOWebSocket`) serves HTTP/1.1, streaming responses, multipart uploads, and WebSocket upgrades over:
  1. **Private Unix socket** (`/tmp/macha-sv-XXXXXXXX/supervisor.sock`) bridged into the Core VM at `/tmp/macha-supervisor.sock` (`direction: .into`). Core authenticates to this socket by possession; macHA verifies `/tmp` has the sticky bit and the socket directory is `0700` owned by the current user.
  2. **Per-app gateways** (`SupervisorAppGateway`) bound to a dedicated TCP port on the `vmnet` gateway (accepting only that guest's IP) plus an optional per-app Unix socket bridged into the app VM at `/run/supervisor.sock`.
- **`CoreSupervisorControl` & `SupervisorCoreAPIProxy`** communicate in the reverse direction over `/tmp/macha-core.sock` (`direction: .outOf`), letting macHA drive Core backup freeze/unfreeze hooks, auth user lookups, Ingress user resolution, and Core API proxying.
- **`SupervisorRouter`** implements both **V1** (including legacy `/homeassistant/*` and `/addons/*` aliases) and **`/v2`** (using `/apps/*`, `/store/apps/*`, `/network/interfaces/*`, and V2 stats formats) while rejecting version-mismatched paths.

## Supervisor Apps (Add-ons)

- **`SupervisorAppRegistry`** persists installed app metadata, options, and state in the data directory.
- **`SupervisorAppDefinition`** parses and validates `config.yaml`/`config.json`, checking architecture (`aarch64`), image templates (`{arch}` substitution), port mappings, shared folder mappings, Ingress settings, services, discovery, and capability flags.
- **`SupervisorAppRuntime`** orchestrates install, uninstall, start, stop, restart, rebuild, update, auto-boot (`boot: auto`), and HTTP/TCP watchdog probes (default 30s interval, 3 failures before restart, up to 3 retries).
- **`SupervisorAppVM` / `SupervisorAppVMFactory`** prepares each app's VM, resolves or builds its image, creates its isolated `SupervisorAppGateway` with a 256-bit random token (`SUPERVISOR_TOKEN` / `HASSIO_TOKEN`), configures `PortForwarder` listeners for exposed ports, and streams stdout/stderr to `SupervisorAppLogs`.
- **`SupervisorAppImageBuilder`** supports local Dockerfile-based apps (`build.yaml`/`build.yml`/`build.json`) by invoking an external `docker`, `podman`, or `container` CLI and importing the resulting image into `ImageStore`.

## Networking, Discovery & Ingress

- **Virtual networking**: Each VM gets a `VmnetNetwork` interface on macOS's `vmnet` subnet, with the host gateway providing NAT and DNS (`configuration.dns`).
- **`PortForwarder`**: Uses `Network.framework` (`NWListener` / `NWConnection`) to forward TCP and UDP ports from host interfaces (`127.0.0.1` and active `en*` LAN interfaces) to the guest VM's `vmnet` IP, and advertises Home Assistant via Bonjour (`.local`).
- **`MDNSRelay`**: Relays IPv4 (`224.0.0.251:5353`) and IPv6 (`ff02::fb:5353`) mDNS traffic between Core's `vmnet` interface and active `en*` LAN interfaces so Home Assistant integrations can discover LAN devices. It rewrites unicast-response question bits to multicast (`multicastMDNSQuestions`) and uses `MDNSLoopGuard` (2-second TTL, 512-entry cache) to prevent packet echo loops.
- **`SupervisorIngress`**: Proxies HTTP requests, WebSocket connections (`SupervisorIngressWebSocket`), and streaming uploads (`SupervisorIngressUpload`) from Core to app VMs under `/api/hassio_ingress/<token>/...`. It validates session cookies via `SupervisorIngressSessions`, enforces `panel_admin` requirements, strips Supervisor auth tokens before forwarding, and injects `X-Ingress-Path` / user headers.

## Storage, External Disks & Mounts

- **`SharedFolderOrigins`** (`MachaPreferences.swift`) maps `/media`, `/share`, `/ssl`, `/backup`, and `/app_configs` to default directories under `~/Library/Application Support/macha/` or validated user-specified host paths.
- **`MacOSExternalDiskDiscovery`** (`HostExternalDisks.swift`) uses `FileManager` and `DiskArbitration` to discover mounted external volumes (excluding disk images and virtual interfaces) and expose them to Home Assistant.
- **`SupervisorMountsEndpoint`** manages `cifs` (via `/sbin/mount_smbfs`, SMB 2.0–3.1.1), `nfs` (via `/sbin/mount_nfs`), and `disk` mounts for `backup`, `media`, and `share` usage. Because running VMs cannot hot-plug virtiofs shares, changes to `media` or `share` mounts flag `coreRestartRequired` in Repairs and the menu bar.

## USB-Serial Port Bridging

- **`HostUSBSerialDevices`** enumerates macOS `/dev/cu.*` USB-serial devices via IOKit, extracting vendor/product metadata and generating deterministic `/dev/serial/by-id/...` aliases.
- **`SerialPortRegistry`** enforces exclusive single-VM ownership across Core and running apps. Devices referenced in an app's options are claimed by that app; other enabled devices are passed to Core.
- **`SerialPortBridge`** opens the host `/dev/cu.*` character device with the configured baud rate (300–4,000,000 bps, default 115,200) and bridges bytes bidirectionally over a `virtio-console` device (`/dev/hvcN`), which `ContainerGuestRuntime` bind-mounts inside the guest at both `/dev/cu.*` and its `/dev/serial/by-id/*` aliases. If an already-bridged adapter is unplugged and re-plugged, the bridge monitors for reappearance and reconnects automatically.

## Host Audio Bridge (PulseAudio)

- **`HostAudioDevices`** enumerates macOS CoreAudio input and output devices for `/hardware/audio` and per-app `audio_input` / `audio_output` options.
- **`PulseAudioBridge`** (`PulseAudioClientSession`, `PulseAudioProtocol`, `HostAudioPlayback`, `HostAudioCapture`) speaks the PulseAudio Native Protocol over a per-app Unix domain socket bridged into Supervisor app VMs declaring `audio: true` at `/run/audio/pulse.sock` (with `/etc/pulse/client.conf`, `/etc/asound.conf`, and `PULSE_SERVER` configured automatically). Playback and recording streams are routed directly to macOS CoreAudio devices.

## Bluetooth Proxy

- **`BluetoothProxyService`** (`CoreBluetoothBridge`, `ESPHomeNativeAPI`) exposes the Mac's built-in Bluetooth radio to Home Assistant Core over the private `vmnet` gateway as an ESPHome Bluetooth Proxy (`_esphomelib._tcp.local.` announced exclusively to the Core VM via `MDNSRelay`). See [Bluetooth Proxy Design](bluetooth-proxy.md) for protocol and lifecycle details.

## Self-Updating

- **`MachaUpdateChecker`** polls GitHub Releases (`evilmarty/macha`) for the configured Supervisor channel (`stable`, `beta`, `dev`) with ETag caching.
- **`MachaUpdater`** validates the install location (rejecting non-bundle or translocated paths), downloads `macHA-<version>.zip`, verifies its SHA-256 digest and code-signing identity (`MachaCodeSignatureVerifier`), and swaps/relaunches `macHA.app` atomically via **Check for Updates…** or `POST /supervisor/update`.

## Backups & Restores

- **Archive engine**: `BackupArchiveCreator`, `BackupArchiveRestorer`, and `BackupArchiveValidator` use `CBackupArchive` (`libarchive` + `zlib`) for streaming PAX-restricted tar/gzip archives and `swift-sodium` (`SecureTarV3`) for encrypted Home Assistant backups (Argon2id key derivation + BLAKE2b subkey derivation + authenticated stream encryption, without writing plaintext to disk).
- **Backup coordination**: `SupervisorBackupCoordinator` drives Core's freeze/unfreeze hooks (`SupervisorBackupFreezeController`), snapshots Core config, installed apps, and shared folders, and writes to local or mounted backup storage.
- **Crash-safe restores**: `SupervisorRestoreCoordinator` uses `SupervisorRestoreJournal` (`restore-journal.plist`) and `SupervisorGuestFence` (`supervisor.plist`) to stage a candidate restore directory, verify it, atomically swap `config` and `ssl` while Core is stopped, restart Core, and finalize or reconcile on failure. See [Data Layout, Security & Recovery](data-security-and-recovery.md) for the exact state machine.
