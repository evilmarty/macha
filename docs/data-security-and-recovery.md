# Data Layout, Security & Recovery

## Data Directory Layout

macHA stores all persistent state under `~/Library/Application Support/macha/` (with `0700` permissions, owned by the current macOS user):

```text
~/Library/Application Support/macha/
├── macha.lock                  # Exclusive flock(2) lock preventing concurrent macHA instances
├── supervisor.plist            # Supervisor setup state, Core options, and SupervisorGuestFence record
├── restore-journal.plist       # Present only during an active or interrupted restore (crash recovery)
├── vmlinux-6.18.56-208-debug   # Cached Kata arm64 Linux kernel (SHA-256 verified)
├── vminit-0.60.1.ext4          # Cached read-only Apple containerization init filesystem
├── config/                     # Home Assistant Core persistent /config (0700)
├── ssl/                        # SSL certificates mounted at /ssl (0700 strictly enforced)
├── media/                      # Default /media shared folder
├── share/                      # Default /share shared folder
├── app_configs/                # Per-app persistent /config directories
├── backups/                    # Local backup archives (backups/local/) and temporary transfers
├── logs/                       # Rotated Core, Supervisor, and per-app log files
├── uploads/                    # Staged multipart backup uploads
└── runs/                       # Ephemeral cloned .ext4 root filesystems for running VMs
```

Runtime Unix domain sockets are created in a private per-session temporary directory under `/tmp/macha-sv-XXXXXXXX/` (`0700`, verified against `/tmp` sticky bit and ownership):
- `supervisor.sock` — Bridged into the Core VM at `/tmp/macha-supervisor.sock`.
- `core.sock` — Bridged out of the Core VM from `/tmp/macha-core.sock`.

## Security Model & Trust Boundaries

1. **Single-instance locking & directory privacy**: `MachaRuntime` acquires a non-blocking exclusive `flock` on `macha.lock` before inspecting state or starting VMs. `SupervisorConfigurationLayout`, `SupervisorSetup`, and `SupervisorRestoreJournal` open directories with `O_NOFOLLOW | O_DIRECTORY` and verify `st_uid == getuid()` and `st_mode & 0o077 == 0` on sensitive directories (`config`, `ssl`, socket directories).
2. **Core vs. App isolation**:
   - Core talks to the Supervisor over its private Unix socket (`supervisor.sock`) authenticated by socket possession.
   - **Apps never receive Core's socket.** Each running app gets its own `SupervisorAppGateway` bound to a dedicated port (accepting only that guest's `vmnet` IP) and optional per-app Unix socket, authenticated with a unique 256-bit random hex token (`SUPERVISOR_TOKEN` / `HASSIO_TOKEN`) compared in constant time.
   - `SupervisorAppGateway` strictly authorizes every app request against the app's declared manifest permissions (`hassio_api`, `hassio_role`, `homeassistant_api`, `auth_api`, `services`, `discovery`) and blocks path traversal (`..`, `//`, `\`) as well as `/core/api/hassio*` and `supervisor/*` WebSocket commands.
3. **Ingress authorization**: `SupervisorIngress` issues per-app random ingress tokens, validates session cookies via `SupervisorIngressSessions`, enforces `panel_admin` when required, and strips `X-Supervisor-Token` / `X-Hassio-Key` headers before forwarding requests or WebSockets to app VMs.
4. **Encrypted backups**: `SecureTarV3` derives a 32-byte root key using Argon2id (`crypto_pwhash_alg_argon2id13`, 8 ops, 16 MiB) and per-archive subkeys using BLAKE2b with `"SecureTarv3"` personalization, streaming directly without writing plaintext to disk and zeroing key material with `sodium_memzero`.
5. **Process capabilities**: Guests can drop `CAP_NET_ADMIN` when requested (`dropNetAdmin`), and initial Supervisor setup runs Core on an `IsolatedGuestInterface` with no LAN/internet reachability.

## macOS Entitlements & Privacy Permissions

Configured in `Support/entitlements.plist` and `Support/Info.plist`:

| Entitlement / Usage Key | Purpose |
| --- | --- |
| `com.apple.security.virtualization` | Required to boot Linux VMs via `Virtualization.framework` / `containerization`. |
| `NSLocalNetworkUsageDescription` | Required to expose Home Assistant on LAN interfaces and relay mDNS discovery. |
| `NSLocationUsageDescription` | Optional. Allows reading the Mac's current Wi-Fi SSID to report host network status in Home Assistant. Prompted via a banner in **Preferences…** until granted. |
| `NSRemovableVolumesUsageDescription` | Required when external USB/Thunderbolt drives are configured for `backup`, `media`, or `share` mounts. |
| `NSAppleEventsUsageDescription` | Required only if **Host power control** (`AllowHostPowerControl`) is enabled so macHA can request macOS reboot/shutdown. |
| `NSBluetoothAlwaysUsageDescription` | Required when the built-in **Bluetooth Proxy** (`BluetoothProxyEnabled`) is enabled to scan and connect to nearby BLE devices (see [Bluetooth Proxy Design](bluetooth-proxy.md)). |
| `NSMicrophoneUsageDescription` | Required when Supervisor apps with `audio: true` capture audio from the Mac's microphone via `PulseAudioBridge`. |

## Logging

- **File capture & rotation**: Core (`LogStore`), Supervisor (`SupervisorLog`), and each app (`SupervisorAppLogs`) write to rotating files under `~/Library/Application Support/macha/logs/`.
  - Controlled by `LogMaxBytes` (default `1048576` bytes, range `1`–`67108864`) and `LogGenerations` (default `3`, range `1`–`100`, with `LogMaxBytes × LogGenerations ≤ 67108864`).
- **Unified Logging**: Live output also streams to macOS Unified Logging (`UnifiedLogging.swift`), viewable in **Console.app** or via **Core > Logs** in the menu bar.
- **Privacy note**: Core, Supervisor, and app logs may contain tokens, credentials, or device metadata; sanitize logs before sharing them in bug reports.

## Crash Safety & Recovery

macHA uses two durable on-disk safety mechanisms to prevent data corruption if macHA crashes, is force-quit, or the Mac loses power mid-operation:

### 1. Guest Fence (`SupervisorGuestFence`)
Before launching any VM, macHA records the current macOS boot session UUID (`kern.bootsessionuuid`) and its own process identity (`pid` + kernel `kp_proc.p_starttime`) in `supervisor.plist`. The fence is cleared **only** after all guests (Core and apps) are verified stopped.

On next startup, `SupervisorGuestFence.inspect()` evaluates the stored record:
- **Clear**: No fence present; normal startup proceeds.
- **Recoverable**: Either the Mac has rebooted (`boot != currentBoot`) or the previous macHA process is confirmed dead (PID gone or start time mismatch), proving no orphaned `Virtualization.framework` XPC guest from that session can still be running. macHA performs automated recovery before starting.
- **Active**: Same boot session and owning process is still alive (or fence state is ambiguous) → macHA refuses to start (`rebootRequired`) to avoid dual-mounting `config` or corrupting ext4/SQLite state.

### 2. Restore Journal (`SupervisorRestoreJournal`)
Restoring a backup follows a strict journaled state machine persisted in `restore-journal.plist` with device/inode verification and `fsync` barriers:

1. `building` — Reserves `restore-<job>/` workspace and extracts/verifies the candidate restore without touching live `config/` or `ssl/`.
2. `prepared` — Candidate is verified and ready; Core and restore guests are stopped.
3. `committing` → `swapped` — Atomically swaps `config` and `ssl` with the candidate directories.
4. Core restarts to validate the restored configuration.
5. `finalizing` (or `aborting`) — Cleans up old directories and removes `restore-journal.plist`.

If `restore-journal.plist` exists at startup, `SupervisorRestoreJournal.requireClearForStartup` blocks normal boot until reconciliation completes.

### Troubleshooting & Recovery Guidance
- **Never delete `config/`, `supervisor.plist`, or `restore-journal.plist` to bypass a recovery prompt.** Doing so can leave a partial restore un-reconciled or risk concurrent guest access.
- If macHA reports that a previous guest may still be running, **restart your Mac** before launching macHA again.
- For startup failures, inspect **Core > Logs** and **Core > Show Error**, and verify:
  - Free disk space (especially on first launch for kernel/image downloads).
  - Internet connectivity for pulling OCI images.
  - Valid code signing with `com.apple.security.virtualization`.
  - No port conflict on the configured Core HTTP port (default `8123`) and macOS firewall / Local Network permission settings.
