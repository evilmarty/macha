# Development & Testing

## Prerequisites

- Apple silicon Mac running **macOS 26 or later**.
- **Swift 6.2+** and Xcode Command Line Tools.
- An **Apple Development** code-signing identity in your keychain capable of signing `com.apple.security.virtualization`.
- Optional: `docker`, `podman`, or Apple's `container` CLI if testing local Dockerfile-based app builds.

## Building & Signing the App Bundle

Use `scripts/build-app.sh` to build the release binary, compile `Support/AppIcon.icon`, assemble `dist/macHA.app`, and sign it with `Support/entitlements.plist`:

```sh
sh scripts/build-app.sh
open dist/macHA.app
```

If you have zero or multiple `Apple Development:` identities installed, find the identity hash with `security find-identity -v -p codesigning` and pass `CODE_SIGN_IDENTITY` explicitly (or pass `CODE_SIGN_IDENTITY="-"` for an ad-hoc signed local build):

```sh
CODE_SIGN_IDENTITY="Apple Development: ..." sh scripts/build-app.sh
```

`scripts/build-app.sh` verifies the bundle with `codesign --verify --strict dist/macHA.app`.

## Creating a GitHub Release

Use `scripts/release.sh` to build `dist/macHA.app` (defaulting to ad-hoc signing `CODE_SIGN_IDENTITY="-"` unless overridden), package it as `dist/macHA-<version>.zip` and `dist/macHA-<version>.dmg`, and publish a GitHub release tagged `v<version>` using `CFBundleShortVersionString` from `Support/Info.plist`:

```sh
sh scripts/release.sh
```

The script aborts before building if a GitHub release for that version already exists. Additional flags (such as `--draft` or `--prerelease`) are forwarded to `gh release create`.

Pushing a change to `Support/Info.plist` on `main` also triggers `.github/workflows/release.yml`, which automatically builds and creates a draft GitHub release if `v<version>` does not already exist as a release (published or draft) or git tag.

## Running Tests

Run the full Swift unit test suite:

```sh
swift test
```

Run a single test target or specific test class:

```sh
swift test --filter MachaCoreTests
swift test --filter MachaTests
swift test --filter SupervisorRouterTests
```

### End-to-End VM Integration Tests
`Tests/MachaCoreTests/SupervisorAppVMIntegrationTests.swift` contains full VM boot and supervised lifecycle tests. They are skipped by default during `swift test` and only run when pointed at a disposable directory via environment variables (such as `MACHA_FRESH_BOOT_TEST_DIR` or `MACHA_SUPERVISED_TEST_DIR`).

## Architectural Conventions

- **Small guest runtime boundary**: Shared VM infrastructure belongs behind `GuestRuntimeModule` / `GuestRuntimeGuest` (`Sources/MachaCore/GuestRuntime.swift`, implemented by `ContainerGuestRuntime.swift`), keeping Home Assistant Core and Supervisor app policy and lifecycle orchestration separate.
- **Actor isolation & Swift 6 concurrency**: Lifecycle managers (`MachaRuntime`, `SupervisorRuntimeSession`, `SupervisorAppRuntime`, `SupervisorIngress`, `SupervisorAppGateway`, `SerialPortRegistry`) are Swift `actor`s; UI coordination (`Supervisor`, `AppDelegate`) is `@MainActor`. All cross-boundary types conform to `Sendable`.
- **Fail-closed filesystem & transport validation**: Security-sensitive paths (`config`, `ssl`, socket directories, custom shared folders, backup entries) validate ownership, permissions, and absence of symlinks (`O_NOFOLLOW`) before use.
- **Supervisor API versioning**: New or updated Supervisor endpoints should handle both V1 and `/v2` semantics via `SupervisorAPIVersion` in `SupervisorRouter.swift` and have corresponding coverage in `SupervisorV2APITests.swift`.

## Preferences & `defaults` Domain

User preferences live in the `app.macha.supervisor` domain (`Sources/MachaCore/MachaPreferences.swift`). Keys marked *on launch* take effect after restarting macHA:

| Key | Type | Default | Notes |
| --- | --- | --- | --- |
| `StartCoreAutomatically` | `Bool` | `true` | Auto-start Core when macHA launches (*on launch*). |
| `AllowHostPowerControl` | `Bool` | `false` | Enable `/host/reboot` and `/host/shutdown`. |
| `BluetoothProxyEnabled` | `Bool` | `false` | Expose this Mac's Bluetooth radio as an ESPHome Bluetooth Proxy. |
| `LogMaxBytes` | `Int` | `1048576` | Max bytes per rotated log file (`1`–`67108864`, *on launch*). |
| `LogGenerations` | `Int` | `3` | Rotated log file count (`1`–`100`; product with `LogMaxBytes` ≤ `67108864`, *on launch*). |
| `SharedFolderOrigins` | `Dictionary` | `{}` | Custom absolute directory paths for `media`, `share`, `backup`, `ssl`, `app_configs`. |
| `SerialPortConfigurations` | `Array` | `[]` | Enabled `/dev/cu.*` serial port mappings (`devicePath`, `baudRate`). |

```sh
defaults read app.macha.supervisor
defaults write app.macha.supervisor StartCoreAutomatically -bool false
defaults delete app.macha.supervisor <key>
```
