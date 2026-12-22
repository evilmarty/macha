# macOS Bluetooth Proxy (`CoreBluetooth` → Home Assistant)

This document details the architecture, protocol design, macOS `CoreBluetooth` constraints, security model, and phased implementation plan for exposing the Mac's built-in Bluetooth Low Energy (BLE) radio to Home Assistant Core in **macHA** (tracked in [#26](https://github.com/evilmarty/macha/issues/26)).

---

## 1. Problem Statement

Home Assistant Core runs inside a lightweight Linux VM managed by Apple's `containerization` (`Virtualization.framework`) runtime using a stock upstream OCI image (`ghcr.io/home-assistant/home-assistant:stable`) and the Kata arm64 Linux kernel.

Inside that Linux VM:
- There is no access to the Mac's built-in Bluetooth controller (which macOS `bluetoothd` owns exclusively).
- There is no `bluetoothd` or `dbus-daemon` running on the host or inside the Core container.
- Apple's `containerization` runtime on macOS 26 does not expose raw USB passthrough (and `VZUSBPassthroughDevice` in macOS 27+ only applies to external USB accessories, not the Mac's internal Bluetooth radio).

Home Assistant relies heavily on BLE for local device discovery, sensors (BTHome, SwitchBot, Govee, Xiaomi, Ruuvi, Inkbird), actuators, and presence tracking.

---

## 2. Architecture Overview

macHA bridges the Mac's built-in Bluetooth radio into Home Assistant Core by running a **native Swift ESPHome Bluetooth Proxy** inside `MachaCore`. The proxy speaks the **ESPHome Native API** (protobuf over TCP) strictly across the private `vmnet` host↔guest network interface and announces itself exclusively to the Core VM via mDNS (`_esphomelib._tcp.local.`).

```mermaid
flowchart LR
    subgraph macOS["macOS Host (macHA)"]
        CB["CoreBluetooth<br/>(CBCentralManager)"]
        Bridge["CoreBluetoothBridge<br/>• MAC resolution + fallback<br/>• BLE AD TLV encoder<br/>• GATT handle table"]
        API["ESPHomeNativeAPI<br/>• Protobuf varint codec<br/>• Plaintext / Noise framing<br/>• Keepalive pings"]
        Proxy["BluetoothProxyService<br/>TCP listener on vmnet gateway:6053<br/>(accepts Core guest IP only)"]
        MDNS["MDNSRelay<br/>Guest-only _esphomelib._tcp.local.<br/>PTR / SRV / TXT / A records"]

        CB --> Bridge --> API --> Proxy
        Proxy -.-> MDNS
    end

    subgraph VM["Linux Guest VM (Home Assistant Core)"]
        ZC["zeroconf<br/>(python-zeroconf)"]
        ESPH["esphome integration<br/>(aioesphomeapi + bleak-esphome)"]
        HABT["habluetooth / bluetooth<br/>Central BLE Manager"]
        INT["BLE Integrations<br/>BTHome, SwitchBot, Govee, Xiaomi, ..."]

        ZC --> ESPH --> HABT --> INT
    end

    MDNS -- "vmnet multicast (guest only)" --> ZC
    Proxy <-- "vmnet TCP (gateway ↔ guest)" --> ESPH
```

### Key Properties
- **Built-in Mac radio**: Shares the Mac's internal Bluetooth hardware cleanly with macOS via `CoreBluetooth`.
- **Zero Linux VM / Core image modifications**: Works with the unmodified upstream `home-assistant:stable` container and Kata kernel—no custom kernel modules, no `dbus-daemon`, no `bluetoothd`, and no custom Home Assistant integration.
- **First-class Home Assistant integration**: Home Assistant's built-in `esphome` integration feeds advertisements and GATT operations directly into `habluetooth`, making all standard BLE integrations work out of the box and seamlessly deduplicating with any physical ESP32 proxies on the LAN.
- **Dynamic lifecycle**: Can be enabled or disabled at runtime in **Preferences…** without restarting the Core VM.

---

## 3. Architectural Decision Record: Why ESPHome Native API?

| Approach | Built-in Mac Radio? | Works on macOS 26? | Stock HA Image & Kernel? | Summary |
| --- | :---: | :---: | :---: | --- |
| **Native Swift ESPHome Bluetooth Proxy** (`CoreBluetooth` → ESPHome Native API) | **Yes** | **Yes** | **Yes** | **Selected.** Compact, versioned protobuf protocol designed specifically for remote BLE adapters with explicit capability flags. |
| **Virtual BlueZ / D-Bus Bridge** (`CoreBluetooth` → `/run/dbus/system_bus_socket` over vsock) | Yes | Yes | Fragile | **Rejected.** Requires implementing the full D-Bus wire protocol, SASL auth, `org.freedesktop.DBus`, and `org.bluez` object hierarchy. `bluetooth_adapters`/`habluetooth` also probes Linux sysfs and BlueZ `mgmt` sockets, and the bridge still inherits every `CoreBluetooth` constraint. |
| **USB Passthrough** (`VZUSBPassthroughDevice` + `AccessoryAccess`) | **No** (external USB dongles only) | **No** (macOS 27+ API) | **No** (needs USB/BT kernel modules, firmware, + guest BlueZ/D-Bus) | **Deferred as future complement** for external USB Bluetooth dongles on macOS 27+; cannot expose the Mac's built-in radio. |
| **Raw HCI over `virtio-console`** (`btattach` / `hci_uart`) | **No** | No | No | **Not feasible.** macOS `bluetoothd` holds exclusive control of the HCI transport and exposes no raw HCI socket API. |

---

## 4. ESPHome Native API Protocol Specification

Home Assistant's `aioesphomeapi` connects over TCP (default port `6053`) using a simple length-prefixed protobuf frame format.

### 4.1 Plaintext Wire Framing
Each frame consists of:
1. **Preamble byte**: `0x00` (plaintext framing).
2. **Payload length**: unsigned protobuf Base-128 varint.
3. **Message type ID**: unsigned protobuf Base-128 varint.
4. **Payload bytes**: serialized protobuf message of the given length.

*(Optional Noise framing uses preamble `0x01` with `Noise_NNpsk0_25519_ChaChaPoly_SHA256`, planned for Phase 3 if LAN exposure or explicit PSK is ever desired.)*

### 4.2 Message Set

#### Phase 1 — Core Handshake & BLE Advertisement Scanning
| Direction | Message Name | Type ID | Purpose |
| --- | --- | :---: | --- |
| Client → Proxy | `HelloRequest` | `1` | Negotiates client name and API version (`1.10+`). |
| Proxy → Client | `HelloResponse` | `2` | Returns API version (`1.10`), server info (`macHA`), and node name. |
| Client → Proxy | `AuthenticationRequest` | `3` | Passwordless connect (plaintext on private `vmnet`). |
| Proxy → Client | `AuthenticationResponse` | `4` | Returns `invalid_password = false`. |
| Bidirectional | `DisconnectRequest` / `DisconnectResponse` | `5` / `6` | Graceful session teardown. |
| Bidirectional | `PingRequest` / `PingResponse` | `7` / `8` | Keepalive liveness checks. **Important**: Home Assistant only pings idle proxies, which an actively scanning proxy never is; the proxy must send periodic `PingRequest` frames (e.g., every 20s) to detect dead TCP clients. |
| Client → Proxy | `DeviceInfoRequest` | `9` | Queries node identity and Bluetooth proxy feature flags. |
| Proxy → Client | `DeviceInfoResponse` | `10` | Reports `name`, `friendly_name`, `mac_address`, `bluetooth_proxy_feature_flags`, and `bluetooth_mac_address`. |
| Client → Proxy | `ListEntitiesRequest` | `11` | Requests ESPHome entities (proxy exposes none). |
| Proxy → Client | `ListEntitiesDoneResponse` | `19` | Immediately signals end of entity list. |
| Client → Proxy | `SubscribeBluetoothLEAdvertisementsRequest` | `66` | Starts forwarding BLE advertisements (`flags` bit 0 = `RAW_ADVERTISEMENTS`). |
| Client → Proxy | `UnsubscribeBluetoothLEAdvertisementsRequest` | `87` | Stops forwarding BLE advertisements for this client. |
| Proxy → Client | `BluetoothLERawAdvertisementsResponse` | `93` | Batches one or more `BluetoothLERawAdvertisement` messages (`address: uint64`, `rssi: sint32`, `address_type: uint32`, `data: bytes`). |
| Proxy → Client | `BluetoothScannerStateResponse` | `126` | Reports scanner state (`IDLE`, `STARTING`, `RUNNING`, `FAILED`, `STOPPING`) and mode (`PASSIVE` / `ACTIVE`). |

#### Feature Flags (`DeviceInfoResponse.bluetooth_proxy_feature_flags`)
| Flag | Bit | Phase | Notes |
| --- | :---: | :---: | --- |
| `PASSIVE_SCAN` | `1 << 0` | Phase 1 / 3 | Advertised when `CBCentralManagerScanOptionActive` is supported. |
| `ACTIVE_CONNECTIONS` | `1 << 1` | Phase 2 | Enables GATT connections through the proxy. |
| `REMOTE_CACHING` | `1 << 2` | Phase 2 | Required for active connections; HA caches GATT tables by handle. |
| `PAIRING` | `1 << 3` | Not supported | macOS handles BLE pairing automatically on encrypted characteristics. |
| `CACHE_CLEARING` | `1 << 4` | Phase 2 | Clears cached GATT table for a device. |
| `RAW_ADVERTISEMENTS` | `1 << 5` | Phase 1 | Enables batched `BluetoothLERawAdvertisementsResponse` (`93`). |
| `FEATURE_STATE_AND_MODE` | `1 << 6` | Phase 1 / 3 | Enables `BluetoothScannerStateResponse` (`126`) and mode reporting. |
| `CONNECTION_PARAMS_SETTING` | `1 << 7` | Not supported | `CoreBluetooth` does not expose connection interval/latency tuning. |

#### Phase 2 — Active GATT Connections (Implemented)
- `SubscribeBluetoothConnectionsFreeRequest` (`80`) / `BluetoothConnectionsFreeResponse` (`81`)
- `BluetoothDeviceRequest` (`68`) / `BluetoothDeviceConnectionResponse` (`69`)
- `BluetoothGATTGetServicesRequest` (`70`) / `BluetoothGATTGetServicesResponse` (`71`) / `BluetoothGATTGetServicesDoneResponse` (`72`)
- `BluetoothGATTReadRequest` (`73`) / `BluetoothGATTReadResponse` (`74`)
- `BluetoothGATTWriteRequest` (`75`)
- `BluetoothGATTReadDescriptorRequest` (`76`) / `BluetoothGATTWriteDescriptorRequest` (`77`)
- `BluetoothGATTNotifyRequest` (`78`) / `BluetoothGATTNotifyDataResponse` (`79`)
- `BluetoothGATTErrorResponse` (`82`) / `BluetoothGATTWriteResponse` (`83`) / `BluetoothGATTNotifyResponse` (`84`)
- `BluetoothDeviceClearCacheResponse` (`86`)

---

## 5. macOS `CoreBluetooth` Deep Dive & Constraints

macOS `CoreBluetooth` intentionally abstracts away low-level BLE details for privacy and sandboxing. Bridging it reliably to Home Assistant requires handling five specific platform constraints:

### 5.1 48-Bit BLE MAC Addresses vs. `CBPeripheral.identifier`
- **Constraint**: Public `CoreBluetooth` identifies peripherals by a per-Mac 128-bit `UUID` (`CBPeripheral.identifier`), not their 48-bit BLE MAC address.
- **Why real MACs matter in Home Assistant**:
  1. Encrypted BLE advertisement protocols (e.g., encrypted BTHome v2, Xiaomi MiBeacon) include the 48-bit MAC address in their AES-CCM nonce; decryption fails without the real MAC.
  2. Integrations match devices by OUI prefix and use the MAC as the unique device identifier.
  3. `habluetooth` deduplicates advertisements across multiple proxies (e.g., macHA + ESP32 proxies) by MAC address.
- **Resolution strategy**:
  1. Check `advertisementData["kCBAdvDataDeviceAddress"]` (`CBAdvertisementDataDeviceAddress`) if present.
  2. Otherwise invoke `-[CBCentralManager retrieveAddressForPeripheral:]` via Objective-C selector lookup guarded by `responds(to:)` (macHA is distributed with Apple Development / Developer ID signing, not via the Mac App Store).
  3. **Safe fallback**: If neither private mechanism is available (e.g., on a future macOS release), derive a deterministic locally-administered 48-bit MAC (`02:xx:xx:xx:xx:xx`, setting bit 1 of the first octet and clearing the multicast bit 0) from a SHA-256 hash of `peripheral.identifier.uuidString`. Log a single warning to `supervisorLog` so encrypted-beacon limitations are transparent.

### 5.2 Raw BLE Advertisement (AD TLV) Reconstruction
`CoreBluetooth` delivers a parsed `[String: Any]` dictionary (with Advertising Data and Scan Response already merged by macOS) instead of raw HCI LE Advertising Report bytes.

`BLEAdvertisementEncoder` reconstructs standard BLE Core Specification AD structures (`[length: UInt8, type: UInt8, payload...]`) in a deterministic order:

| CoreBluetooth Key | BLE AD Type | Encoding |
| --- | :---: | --- |
| *(synthesized if connectable)* | `0x01` (Flags) | `0x06` (LE General Discoverable + BR/EDR Not Supported) |
| `CBAdvertisementDataLocalNameKey` | `0x09` (Complete Local Name) / `0x08` (Shortened) | UTF-8 bytes |
| `CBAdvertisementDataTxPowerLevelKey` | `0x0A` (TX Power Level) | `Int8` (clamped to `-127...127`) |
| `CBAdvertisementDataServiceUUIDsKey` | `0x03` (16-bit), `0x05` (32-bit), `0x07` (128-bit) | Little-endian UUID bytes (`CBUUID.data` reversed) |
| `CBAdvertisementDataServiceDataKey` | `0x16` (16-bit), `0x20` (32-bit), `0x21` (128-bit) | Little-endian UUID bytes + raw service payload |
| `CBAdvertisementDataManufacturerDataKey` | `0xFF` (Manufacturer Specific Data) | Raw bytes (already prefixed with 2-byte little-endian Company ID) |

> **Note**: Non-standard or proprietary AD types stripped by `CoreBluetooth` before delivery cannot be reconstructed.

### 5.3 Passive vs. Active Scanning
- Public `CoreBluetooth` defaults to active scanning (sending `SCAN_REQ` packets).
- Setting `CBCentralManagerScanOptionActive` (`"kCBScanOptionActive"`) to `false` enables passive scanning on macOS, avoiding extra radio traffic and battery drain on nearby sensors.
- `CBCentralManagerScanOptionAllowDuplicatesKey: true` is required so Home Assistant receives continuous RSSI updates and changing sensor payloads (e.g., BTHome temperature/humidity ticks).

### 5.4 Active GATT Connections & Synthetic ATT Handles
- `CoreBluetooth` does not expose 16-bit ATT handles for `CBService`, `CBCharacteristic`, or `CBDescriptor`.
- Home Assistant (`bleak-esphome`) caches GATT tables by handle and reuses those handles on subsequent connections.
- **Strategy**:
  - On connect, discover all services → all characteristics → all descriptors **before** emitting `BluetoothDeviceConnectionResponse(connected: true)`.
  - Assign deterministic sequential 16-bit synthetic handles (`0x0001`, `0x0002`, …) in stable table order so handle numbers match across reconnects.
  - Intercept descriptor writes to the Client Characteristic Configuration Descriptor (`0x2902` / CCCD) and translate them to `CBPeripheral.setNotifyValue(_:for:)`, since `CoreBluetooth` rejects direct CCCD writes.
  - Limit concurrent connections (default `3` slots via `defaultMaxConnections`) and report availability via `BluetoothConnectionsFreeResponse`.

### 5.5 Pairing & Connection Parameters
- `CoreBluetooth` manages BLE pairing/bonding automatically when a characteristic requires encryption; explicit pairing/unpairing RPCs are not supported and are omitted from `bluetooth_proxy_feature_flags`.
- Connection parameter updates (`CONNECTION_PARAMS_SETTING`) are not exposed by `CoreBluetooth` and are omitted from feature flags.

---

## 6. Networking, Security & Guest-Only Discovery

### 6.1 `vmnet`-Scoped Listener
- `BluetoothProxyService` binds its TCP listener **exclusively** to the Core VM's `vmnet` gateway IPv4 address (already resolved as `gateway` in `MachaRuntime.launchSupervisedGuest`), preferring port `6053` and falling back to an ephemeral port if `6053` is already occupied on that address.
- Every incoming TCP connection is validated against the Core guest's exact `vmnet` IPv4 address (`guest`); connections from any other peer are closed immediately.
- Because the proxy is unreachable from the LAN or other machines, plaintext ESPHome Native API framing is safe on the private `vmnet` link and allows **zero-key, one-click setup** in Home Assistant.

### 6.2 Guest-Only mDNS Auto-Discovery (`MDNSRelay`)
- `MDNSRelay` (`Sources/MachaCore/MDNSRelay.swift`) already holds an IPv4 multicast UDP socket joined to `224.0.0.251:5353` on the `vmnet` gateway interface.
- When `BluetoothProxyService` is active, `MDNSRelay` synthesizes and sends standard mDNS response packets **only on the `gateway` interface** (never on LAN `en*` interfaces):
  - **PTR**: `_esphomelib._tcp.local.` → `macha-bluetooth-proxy._esphomelib._tcp.local.`
  - **SRV**: `macha-bluetooth-proxy._esphomelib._tcp.local.` → `macha-bluetooth-proxy.local.:<port>`
  - **TXT**: `friendly_name=macHA Bluetooth Proxy`, `version=2026.5.1`, `mac=<proxy-mac-no-colons>`, `platform=macOS`, `board=mac`, `network=ethernet`
  - **A**: `macha-bluetooth-proxy.local.` → `<gateway-ipv4>`
- Announcements are sent when the proxy starts, in response to guest PTR/ANY queries for `_esphomelib._tcp.local.`, and followed by `TTL=0` goodbye packets when the proxy stops.
- Home Assistant's `zeroconf` integration immediately surfaces a **"Discovered: macHA Bluetooth Proxy"** card under **Settings → Devices & Services**.

---

## 7. macOS Permissions, Preferences & Failure Handling

### 7.1 `Info.plist` Usage Description
`Support/Info.plist` must include:
```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>macHA scans for nearby Bluetooth devices to expose them to Home Assistant.</string>
```
Without this key, macOS terminates the app with a TCC violation when `CBCentralManager` is instantiated.

### 7.2 Opt-In Preference & Permission UX
- `MachaPreferences` adds `BluetoothProxyEnabled` (default `false`) so macHA never triggers an unexpected macOS Bluetooth permission prompt on first launch.
- `BluetoothPermissionController` (`Sources/Macha/BluetoothPermission.swift`) mirrors `WiFiLocationPermissionController`:
  - Reads `CBManager.authorization` without instantiating `CBCentralManager`.
  - When `BluetoothProxyEnabled` is turned on and authorization is `.denied` or `.restricted`, `PreferencesWindowController` displays an inline permission banner with an **Open System Settings** button targeting `x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth`.

### 7.3 Graceful Degradation
Home Assistant Core startup and runtime stability must **never** depend on Bluetooth availability:
- `.poweredOff`: Stop scanning, report `BluetoothScannerStateResponse(state: .idle)` to connected clients, log status, and automatically resume scanning when Bluetooth is turned back on.
- `.unauthorized` / `.unsupported`: Report `.failed` scanner state, log a concise message to `supervisorLog`, and keep Core running normally.
- `.resetting`: Pause scanning until `.poweredOn` fires again, then re-register active scan automatically.
- `BluetoothProxyService` startup failures (e.g., socket bind error) are logged and surfaced as non-fatal warnings—Core continues starting normally.

---

## 8. Module Layout & Phased Roadmap

### Source & Test Files
| File | Responsibility |
| --- | --- |
| `Support/Info.plist` | Adds `NSBluetoothAlwaysUsageDescription`. |
| `Sources/MachaCore/MachaPreferences.swift` | Persists and validates `BluetoothProxyEnabled` (and future Phase 2/3 options). |
| `Sources/MachaCore/ESPHomeNativeAPI.swift` | Dependency-free protobuf varint codec, plaintext frame codec, ESPHome message definitions, and client session state machine. |
| `Sources/MachaCore/CoreBluetoothBridge.swift` | `BluetoothScannerBackend` protocol, `CoreBluetoothScanner` (`CBCentralManager`), MAC address resolution (+ deterministic fallback), and `BLEAdvertisementEncoder`. |
| `Sources/MachaCore/BluetoothProxyService.swift` | Actor owning the `vmnet`-scoped TCP listener, guest IP validation, scanner subscription ref-counting, and lifecycle hooks. |
| `Sources/MachaCore/MDNSRelay.swift` | Guest-only `_esphomelib._tcp.local.` mDNS announcement, query responder, and goodbye packets. |
| `Sources/MachaCore/Runtime.swift` | Starts/stops `BluetoothProxyService` with Core and on live preference toggles (`updateBluetoothProxyEnabled(_:)`). |
| `Sources/Macha/BluetoothPermission.swift` | `BluetoothPermissionController` wrapping `CBManager.authorization` and System Settings deep-link. |
| `Sources/Macha/PreferencesWindowController.swift` & `Sources/Macha/MachaApp.swift` | Bluetooth toggle checkbox, permission banner, and runtime wiring. |
| `Tests/MachaCoreTests/ESPHomeNativeAPITests.swift` | Protobuf codec, frame parsing, handshake, keepalive ping, and advertisement batching tests. |
| `Tests/MachaCoreTests/BLEAdvertisementEncoderTests.swift` | BLE AD TLV encoding and deterministic UUID-to-MAC fallback tests. |
| `Tests/MachaCoreTests/BluetoothProxyServiceTests.swift` | End-to-end TCP proxy tests with a mock scanner backend, peer IP filtering, and Bluetooth state transition tests. |

### Phased Delivery
1. **Phase 1 — BLE Advertisement Scanning (Implemented)**
   - `Info.plist` key, `MachaPreferences` toggle, Preferences UI + permission banner.
   - `ESPHomeNativeAPI`, `CoreBluetoothBridge` (scanning + MAC resolution + AD TLV encoding), `BluetoothProxyService`, guest-only `MDNSRelay` discovery, and `MachaRuntime` wiring.
   - *Enables*: BTHome, Xiaomi, Govee, Ruuvi, Inkbird, SwitchBot sensors, BLE presence tracking.
2. **Phase 2 — Active GATT Connections & Scanner Mode Switching (Implemented)**
   - Connection slot management (`defaultMaxConnections = 3`, `BluetoothConnectionsFreeResponse`), full GATT table discovery with deterministic synthetic 16-bit ATT handles (`1...N`), characteristic & descriptor read/write/notify RPCs over `CBPeripheralDelegate`, dynamic passive/active scanner mode switching (`BluetoothScannerSetModeRequest`), and automatic peripheral disconnect on client disconnect or proxy stop.
   - *Enables*: SwitchBot actuators, BLE locks, scales, and active-control BLE devices.
3. **Phase 3 — Live Status Reporting & Hardening (Implemented)**
   - `BluetoothProxyStatus` live status model (`isRunning`, `scannerState`, `scannerMode`, `connectedClients`, `activeGATTConnections`/`maxGATTConnections`, `lastWarning`) forwarded through `MachaRuntime` and `Supervisor` into `PreferencesWindowController`.
   - Automatic Bluetooth permission status refresh on app activation (`applicationDidBecomeActive`), concise proxy status logging to `supervisorLog`, and updated `README.md` / `docs/bluetooth-proxy.md`.
4. **Future (Optional)**
   - Optional BLE pairing/bonding, Noise PSK support if ever exposed beyond the private `vmnet` link, and `VZUSBPassthroughDevice` on macOS 27+.

---

## 9. Verification Strategy

1. **Automated Unit & Integration Tests (`swift test`)**
   - Protobuf varint/zigzag/length-delimited round-trips and partial/fragmented TCP frame reassembly.
   - BLE AD TLV encoding against known-good raw payloads (BTHome v2, SwitchBot, Apple/Govee manufacturer data, 16/32/128-bit UUIDs).
   - Deterministic locally-administered MAC generation from `UUID`.
   - End-to-end TCP client session against `BluetoothProxyService` using a mock `BluetoothScannerBackend` (verifying handshake, `DeviceInfoResponse`, advertisement batching, peer IP rejection, and `.poweredOff`/`.unauthorized` handling).
   - Guest-only mDNS packet encoding (PTR/SRV/TXT/A + goodbye `TTL=0`).
   - Preferences persistence and permission banner UI state in `MachaTests`.
2. **Bundle Verification**
   - `sh scripts/build-app.sh` succeeds and `dist/macHA.app/Contents/Info.plist` contains `NSBluetoothAlwaysUsageDescription`.
3. **Manual Hardware Verification**
   - Enable Bluetooth proxy in **Preferences…** while Core is running (no Core restart).
   - Grant Bluetooth permission in macOS prompt.
   - Confirm Home Assistant discovers `macHA Bluetooth Proxy` under **Settings → Devices & Services → ESPHome** and connects without a key.
   - Confirm nearby BLE sensors appear and update in Home Assistant.
   - Toggle Bluetooth off in macOS and toggle the preference off in macHA; confirm Core remains healthy and resumes cleanly when re-enabled.
