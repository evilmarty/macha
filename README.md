# macha

macha is a macOS menu-bar supervisor for one Home Assistant Core instance. It
uses Apple's `containerization` library directly; it does not require the
`container` CLI. New installations include the Supervisor API needed for
Home Assistant backups, Supervisor logs, app catalog discovery, and lifecycle
management for apps compatible with macha's isolated runtime.

## Requirements and build

- Apple silicon and macOS 26 or later.
- Swift 6.2 or later and Xcode command-line tools.
- A development signing identity capable of the virtualization entitlement.
- Internet access and sufficient disk space for the Linux kernel, guest runtime,
  and Home Assistant image. The first launch downloads more than 1 GB.

Build and launch:

```sh
sh scripts/build-app.sh
open dist/macha.app
```

The build automatically selects a valid Apple Development signing identity when
exactly one is available. If none or several are available, find identities
with `security find-identity -v -p codesigning` and set `CODE_SIGN_IDENTITY`
explicitly when building:

```sh
CODE_SIGN_IDENTITY="Apple Development: ..." sh scripts/build-app.sh
```

The app must be signed with `com.apple.security.virtualization`. Distribution
signing and notarization have not been established.

On first launch, macha downloads a pinned Kata Containers 4.3.1 ARM64 kernel
archive, verifies its SHA-256 digest, and extracts the guest kernel. Kata's
[kernel build sources](https://github.com/kata-containers/kata-containers/tree/4.3.1/tools/packaging/kernel)
and the [Linux kernel sources](https://www.kernel.org/) are public. It also
retrieves `ghcr.io/apple/containerization/vminit:0.60.1` and the official Home
Assistant Core image. New installations use a pinned Core 2026.12.2 image for
Supervisor compatibility. Existing installations continue using their existing
Core image and do not automatically migrate to Supervisor. Restarting does not
update the image. During initial Supervisor setup, Core's virtual network is
isolated while its private Supervisor sockets remain available; Core then
restarts with normal network access.

## Operation

Allow macha local network access when macOS asks. If access was denied, enable
it in System Settings > Privacy & Security > Local Network before restarting Core.

Core starts when macha opens. The menu's **Open in browser** command opens the
preferred address. The **Core** submenu shows **Downloading** while fetching the
Core image and reflects other startup and restore stages, including
**Preparing**, **Initializing**, **Starting**, **Waiting**, and **Restoring**.
It offers Start/Stop, Restart, and Logs, which opens Core's `home-assistant.log`
in Console.app.
Logs is disabled until the file is available; errors can also be inspected there.
Normal quit attempts a graceful stop; forced termination, crashes and power loss
cannot guarantee one.
If cleanup fails, the app reports the error before offering to quit anyway.

Data belongs to macha under `~/Library/Application Support/macha/`. Core's
persistent `/config` is stored in `config`, separately from SSL certificates
in `ssl`; temporary VM root files are separate. Older layouts are not migrated.
The three most recent captured stdout/stderr files retain up to 1 MiB each.
Core's own `home-assistant.log` is managed separately by Home Assistant.
The three most recent Supervisor lifecycle logs under `logs/supervisor*.log`
also retain up to 1 MiB each and are available through Home Assistant on new
installations. Logs may contain sensitive information.

New installations can create, download, upload, and restore Home Assistant
backups. Backup creation reads live configuration on the host between Home
Assistant's backup hooks; it is not a point-in-time filesystem snapshot.
Encrypted creation and backup validation do not write plaintext contents to
disk. Restoring stops and restarts Core. Validation bounds archive metadata in
memory. Legacy SecureTar v1/v2 encryption
is not authenticated. Native Home Assistant restores may discard extended attributes and
symbolic links; backups accept only relative links to existing files within
their source and reject other links. Temporary cloud-transfer copies expire
after 48 hours.

Apps use a separate VM and a 1 GiB persistent data volume per app. App output is
available in Home Assistant's app log viewer, including live output, and in
`logs/<app-slug>.log` (rotated as `.log.1` and `.log.2`); Supervisor logs
include lifecycle and job outcomes. App output and options may contain sensitive
information.

The runtime rejects apps that require unsupported Linux/Docker capabilities:
`host_network`, `host_pid`, `host_ipc`, `host_uts`, `host_dbus`, `docker_api`,
`full_access`, `privileged`, `kernel_modules`, `devicetree`, `gpio`, `udev`,
`realtime`, `audio`, `video`, `usb`, `uart`, `devices`, and unsupported mapped
folders. Apple's `containerization` 0.60.1 runtime does not expose USB or serial
device passthrough to guest VMs.

Supervisor APIs adapted for macOS include Time (`/time/info`, `/time/options`),
Host info/logs/reload (`/host/info`, `/host/logs*`, `/host/reload`), Network
interface inspection (`/network/info`, `/network/reload`,
`/network/interface/{interface}/info`), and Hardware enumeration
(`/hardware/info`, `/hardware/audio`). HAOS, Linux, and Docker-specific
endpoints (`/os/*` beyond `/os/info`, `/docker/*` mutations, `/host/reboot`,
`/host/shutdown`, `/host/disks*`, `/host/services/*`, `/network/interface/*/update`,
`/accesspoints`, `/vlan/*`, and plugin mutations under `/dns/*`, `/audio/*`,
`/cli/*`, `/multicast/*`, `/observer/*`) are out of scope on macOS and return
compatibility info stubs or explicit unsupported errors.

Ingress supports
authenticated HTTP and WebSocket access from Home Assistant, including File Editor.
Ingress sidebar panels are supported. Apps opting into `ingress_stream` receive POST
uploads as a stream without an overall size limit. Other ingress requests, HTTP
responses, and WebSocket messages are limited to 16 MiB; dynamic ingress ports are
not yet supported. String and object mappings support `share`, `media`, `ssl`,
`backup`, `config`, `homeassistant_config`, `app_config`, and `all_app_configs` (including legacy
app-config aliases), with read-only or read-write permissions. The private
`data` volume is always writable and can be mapped to a custom path. The `backup`
mapping exposes local backup archives, not private work or cloud storage.
Public app configurations are separate from private app data. `share`, `media`,
and public app configurations are not included in backups. App
options support a subset of Supervisor schemas; device and secret-reference
options are not supported. The `homeassistant` Supervisor API role currently
permits Core configuration checks and restarts, not all Core operations; other
elevated roles remain unsupported. Boot and automatic-update settings are not yet
supported, and apps are stopped when macha shuts down. Changed options take
effect in the app's data volume on its next start. App data is not yet
included in backups; update requests requiring a backup are rejected. Removing
an app preserves its data unless config removal is explicitly requested.
Git Pull 9.1.1 cannot perform a fresh clone because its image lacks support for
`chmod --reference`; an existing checkout can still be updated.

If a Supervisor operation is interrupted, macha may require a Mac restart and
manual intervention before retrying. Do not remove the configuration or safety
records to bypass recovery.

### Preferences

Quit macha before changing preferences; they are read when the app launches.
Use the macOS preferences domain `app.macha.supervisor`:

```sh
defaults read app.macha.supervisor
defaults write app.macha.supervisor StartCoreAutomatically -bool false
defaults write app.macha.supervisor LogMaxBytes -int 1048576
defaults write app.macha.supervisor LogGenerations -int 3
defaults write app.macha.supervisor AppRepositories -array 'https://github.com/home-assistant/apps-example'
defaults write app.macha.supervisor CoreImage -string 'ghcr.io/home-assistant/home-assistant@sha256:4003b64579a9a0a585f141ae49a4213d92fa808af47813c8ea7f40bffeba824f'
```

`StartCoreAutomatically` defaults to true. Log limits apply to captured Core,
Supervisor and app logs, not Home Assistant's own log. `LogMaxBytes` accepts
1–67108864 bytes and `LogGenerations` accepts 1–100 files; their product must
not exceed 67108864 bytes. App repositories
are additional to the official repository; replacing the array changes the
list on the next launch, and changes made in Home Assistant update the array.
`CoreImage` applies to supervised installations and must resolve to the
supported image digest. Invalid preferences are reported when read or applied.
Use `defaults delete app.macha.supervisor <key>` to restore a preference's
default; macha writes missing defaults on its next launch.

Macha's private state uses property lists. Older Macha JSON state is not
migrated; stop the old app and its guests and use a new data directory when
switching formats. Home Assistant and app-owned JSON remains unchanged.

New container output and Home Assistant file log entries also appear in
Console.app. Select this Mac and filter by subsystem `app.macha.supervisor`;
categories `core-output` and `home-assistant` identify the source. Existing file
contents are not replayed at launch; entries written to both sources can appear
twice. Unified log retention is managed by macOS, and messages are public and may
contain sensitive information.

At startup macha listens on loopback and active `en*` IPv4 interfaces, using
the same port as Core (normally 8123). If the Mac's hostname also resolves to
the local VM network gateway, macha listens there too; other guests sharing
that network can access Core. It detects the active Home Assistant
HTTP port, including changes made in Home Assistant. If the port cannot be bound
or determined, macha reports the problem rather than choosing a different port.
When the Mac's `.local` hostname resolves to selected listener addresses,
including a LAN address, macha lists it first; numeric addresses remain
available if Bonjour is unavailable on another device. Network-address and
hostname changes require restarting Core.
Home Assistant is exposed to
the selected LAN interfaces, so use Home Assistant's authentication and your
normal firewall policy. macha does not change firewall settings.

macha relays IPv4 mDNS queries from Core's VM to active `en*` local network
interfaces over IPv4 and, when available, IPv6. It returns multicast responses
to the VM over IPv4. This exposes Core's mDNS
queries to those networks and their service advertisements to Core. If the
relay fails, macha reports the problem while leaving Core running; restart Core
after a network-interface change. Relaying IPv6 mDNS does not provide IPv6
connectivity from Core; an IPv6-only or link-local device may still be
unreachable. SSDP, other discovery protocols, and guest service advertisements
to the LAN are not relayed. This is not host networking.

If startup fails, inspect **Core > Logs** and **Core > Show Error**. Check disk space,
internet connectivity, signing, the configured port, and the macOS firewall. Do
not remove the `config` directory unless you intend to delete the Home Assistant
setup.
