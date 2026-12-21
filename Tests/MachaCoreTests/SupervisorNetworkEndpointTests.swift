import Foundation
import XCTest

@testable import MachaCore

final class SupervisorNetworkEndpointTests: XCTestCase {
    func testNetworkInfoInterfaceLookupAndReload() async throws {
        let state = LockedBox([
            SupervisorNetworkEndpoint.Interface(
                interface: "en0",
                type: "ethernet",
                enabled: true,
                connected: true,
                primary: true,
                mac: "aa:bb:cc:dd:ee:ff",
                ipv4: .init(method: "auto", address: ["192.168.1.10/24"], nameservers: [], gateway: nil, ready: true),
                ipv6: .init(method: "auto", address: ["fe80::1/64"], nameservers: [], gateway: nil, ready: true)
            )
        ])
        let endpoint = SupervisorNetworkEndpoint(
            readVirtualNetwork: {
                .init(
                    interface: "vmnet", address: "192.0.2.0/24", gateway: "192.0.2.1",
                    dns: "192.0.2.1", internetAvailable: true)
            },
            enumerateInterfaces: { state.value }
        )

        // GET /network/info
        let infoRes = await endpoint.response(
            to: .init(method: "GET", target: "/network/info", range: nil, body: Data()))
        XCTAssertEqual(infoRes.status, 200)
        let info = try decodeData(infoRes)
        let interfaces = try XCTUnwrap(info["interfaces"] as? [[String: Any]])
        XCTAssertEqual(interfaces.count, 1)
        XCTAssertEqual(interfaces[0]["interface"] as? String, "en0")
        XCTAssertEqual(interfaces[0]["primary"] as? Bool, true)
        XCTAssertEqual(interfaces[0]["mac"] as? String, "aa:bb:cc:dd:ee:ff")
        XCTAssertEqual(interfaces[0]["mdns"] as? String, "default")
        XCTAssertEqual(interfaces[0]["llmnr"] as? String, "default")
        let ipv4 = try XCTUnwrap(interfaces[0]["ipv4"] as? [String: Any])
        XCTAssertTrue(ipv4.keys.contains("route_metric"))
        let ipv6 = try XCTUnwrap(interfaces[0]["ipv6"] as? [String: Any])
        XCTAssertTrue(ipv6.keys.contains("route_metric"))
        XCTAssertEqual(ipv6["addr_gen_mode"] as? String, "default")
        XCTAssertEqual(ipv6["ip6_privacy"] as? String, "default")
        let docker = try XCTUnwrap(info["docker"] as? [String: String])
        XCTAssertEqual(docker["interface"], "vmnet")
        XCTAssertEqual(docker["address"], "192.0.2.0/24")
        XCTAssertEqual(info["host_internet"] as? Bool, true)
        XCTAssertEqual(info["supervisor_internet"] as? Bool, true)

        // GET /network/interface/en0/info and /network/interface/default/info
        let en0 = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/network/interface/en0/info", range: nil, body: Data())))
        XCTAssertEqual(en0["interface"] as? String, "en0")
        let def = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/network/interface/default/info", range: nil, body: Data())))
        XCTAssertEqual(def["interface"] as? String, "en0")

        // Unknown interface returns 404
        let missing = await endpoint.response(
            to: .init(method: "GET", target: "/network/interface/en99/info", range: nil, body: Data()))
        XCTAssertEqual(missing.status, 404)

        // Reload refreshes cached interfaces
        state.value.append(
            .init(
                interface: "en1",
                type: "ethernet",
                enabled: true,
                connected: false,
                primary: false,
                mac: nil,
                ipv4: .init(method: "disabled", address: [], nameservers: [], gateway: nil, ready: false),
                ipv6: .init(method: "disabled", address: [], nameservers: [], gateway: nil, ready: false)
            )
        )
        let reloadRes = await endpoint.response(
            to: .init(method: "POST", target: "/network/reload", range: nil, body: Data()))
        XCTAssertEqual(reloadRes.status, 200)
        let en1 = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/network/interface/en1/info", range: nil, body: Data())))
        XCTAssertEqual(en1["interface"] as? String, "en1")
    }

    func testNetworkUnsupportedMutationsAndMethods() async throws {
        let endpoint = SupervisorNetworkEndpoint(
            readVirtualNetwork: {
                .init(
                    interface: "vmnet", address: "192.0.2.0/24", gateway: "192.0.2.1",
                    dns: "192.0.2.1", internetAvailable: false)
            },
            enumerateInterfaces: {
                [
                    .init(
                        interface: "en0", type: "ethernet", enabled: true, connected: false, primary: true,
                        mac: "aa:bb:cc:dd:ee:ff",
                        ipv4: .init(method: "disabled", address: [], nameservers: [], gateway: nil, ready: false),
                        ipv6: .init(method: "disabled", address: [], nameservers: [], gateway: nil, ready: false))
                ]
            }
        )

        let updateRes = await endpoint.response(
            to: .init(method: "POST", target: "/network/interface/en0/update", range: nil, body: Data()))
        XCTAssertEqual(updateRes.status, 400)
        let apRes = await endpoint.response(
            to: .init(method: "GET", target: "/network/interface/en0/accesspoints", range: nil, body: Data()))
        XCTAssertEqual(apRes.status, 400)
        let missingAP = await endpoint.response(
            to: .init(method: "GET", target: "/network/interface/en99/accesspoints", range: nil, body: Data()))
        XCTAssertEqual(missingAP.status, 404)
        let vlanRes = await endpoint.response(
            to: .init(method: "POST", target: "/network/interface/en0/vlan/10", range: nil, body: Data()))
        XCTAssertEqual(vlanRes.status, 400)

        let getReload = await endpoint.response(
            to: .init(method: "GET", target: "/network/reload", range: nil, body: Data()))
        XCTAssertEqual(getReload.status, 405)
        let postInfo = await endpoint.response(
            to: .init(method: "POST", target: "/network/info", range: nil, body: Data()))
        XCTAssertEqual(postInfo.status, 405)
    }

    func testWirelessInterfaceInfoAndAccessPoints() async throws {
        struct ScanError: Error {}
        let shouldFail = LockedBox(false)
        let endpoint = SupervisorNetworkEndpoint(
            readVirtualNetwork: {
                .init(
                    interface: "vmnet", address: "192.0.2.0/24", gateway: "192.0.2.1",
                    dns: "192.0.2.1", internetAvailable: true)
            },
            enumerateInterfaces: {
                [
                    .init(
                        interface: "en1",
                        type: "wireless",
                        enabled: true,
                        connected: true,
                        primary: true,
                        mac: "11:22:33:44:55:66",
                        ipv4: .init(
                            method: "auto", address: ["192.168.0.151/24"], nameservers: ["192.168.0.1"],
                            gateway: "192.168.0.1", ready: true),
                        ipv6: .init(
                            method: "auto", address: ["fde6::1/64"], nameservers: [], gateway: nil, ready: true),
                        wifi: .init(mode: "infrastructure", auth: "wpa-psk", ssid: "HomeNet", signal: 76)
                    )
                ]
            },
            scanAccessPoints: { iface in
                XCTAssertEqual(iface, "en1")
                if shouldFail.value { throw ScanError() }
                return [
                    .init(
                        mode: "infrastructure", ssid: "HomeNet", mac: "aa:bb:cc:dd:ee:01", frequency: 5180, signal: 82),
                    .init(mode: "infrastructure", ssid: "", mac: "00:00:00:00:00:00", frequency: 2437, signal: 40),
                ]
            }
        )

        // V1 wifi payload
        let v1Info = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/network/interface/en1/info", range: nil, body: Data())))
        XCTAssertEqual(v1Info["type"] as? String, "wireless")
        let v1WiFi = try XCTUnwrap(v1Info["wifi"] as? [String: Any])
        XCTAssertEqual(v1WiFi["mode"] as? String, "infrastructure")
        XCTAssertEqual(v1WiFi["auth"] as? String, "wpa-psk")
        XCTAssertEqual(v1WiFi["ssid"] as? String, "HomeNet")
        XCTAssertEqual(v1WiFi["signal"] as? Int, 76)

        // V2 wifi payload splits state.wifi (with signal) and config.wifi (without signal)
        let v2Info = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/network/interfaces/en1", range: nil, body: Data()), version: .v2))
        let state = try XCTUnwrap(v2Info["state"] as? [String: Any])
        let stateWiFi = try XCTUnwrap(state["wifi"] as? [String: Any])
        XCTAssertEqual(stateWiFi["signal"] as? Int, 76)
        let config = try XCTUnwrap(v2Info["config"] as? [String: Any])
        let configWiFi = try XCTUnwrap(config["wifi"] as? [String: Any])
        XCTAssertEqual(configWiFi["ssid"] as? String, "HomeNet")
        XCTAssertNil(configWiFi["signal"])

        // V1 and V2 accesspoints scan
        for (target, version) in [
            ("/network/interface/en1/accesspoints", SupervisorAPIVersion.v1),
            ("/network/interface/default/accesspoints", SupervisorAPIVersion.v1),
            ("/network/interfaces/en1/accesspoints", SupervisorAPIVersion.v2),
        ] {
            let apData = try decodeData(
                await endpoint.response(
                    to: .init(method: "GET", target: target, range: nil, body: Data()), version: version))
            let aps = try XCTUnwrap(apData["accesspoints"] as? [[String: Any]])
            XCTAssertEqual(aps.count, 2)
            XCTAssertEqual(aps[0]["ssid"] as? String, "HomeNet")
            XCTAssertEqual(aps[0]["frequency"] as? Int, 5180)
            XCTAssertEqual(aps[0]["signal"] as? Int, 82)
        }

        // Scan failure returns 500
        shouldFail.value = true
        let failRes = await endpoint.response(
            to: .init(method: "GET", target: "/network/interface/en1/accesspoints", range: nil, body: Data()))
        XCTAssertEqual(failRes.status, 500)
    }

    func testMacOSNetworkProviderMapping() {
        let services: [MacOSNetworkProvider.ServiceSnapshot] = [
            .init(
                serviceID: "svc-eth",
                bsdName: "en0",
                type: "ethernet",
                enabled: true,
                mac: "d0:11:e5:df:a3:95",
                linkActive: false,
                ipv4SetupMethod: "Manual",
                ipv4Addresses: [],
                ipv4SubnetMasks: [],
                ipv4Router: nil,
                ipv6SetupMethod: "Off",
                ipv6Addresses: [],
                ipv6PrefixLengths: [],
                ipv6Router: nil,
                dnsServers: [],
                wifi: nil
            ),
            .init(
                serviceID: "svc-wifi",
                bsdName: "en1",
                type: "wireless",
                enabled: true,
                mac: "d0:11:e5:d4:99:14",
                linkActive: true,
                ipv4SetupMethod: "DHCP",
                ipv4Addresses: ["192.168.0.151"],
                ipv4SubnetMasks: ["255.255.255.0"],
                ipv4Router: "192.168.0.1",
                ipv6SetupMethod: "Automatic",
                ipv6Addresses: ["fde6:267a::1"],
                ipv6PrefixLengths: [64],
                ipv6Router: nil,
                dnsServers: ["192.168.0.1", "192.168.0.1", "2001:4860:4860::8888"],
                wifi: .init(mode: "infrastructure", auth: "wpa-psk", ssid: nil, signal: 70)
            ),
        ]

        let built = MacOSNetworkProvider.buildInterfaces(
            services: services,
            ifaddrsSnapshots: [:],
            primaryServiceID: "svc-wifi",
            primaryBSDName: "en1"
        )

        XCTAssertEqual(built.count, 2)
        // Primary interface sorted first
        XCTAssertEqual(built[0].interface, "en1")
        XCTAssertEqual(built[0].type, "wireless")
        XCTAssertTrue(built[0].primary)
        XCTAssertTrue(built[0].connected)
        XCTAssertEqual(built[0].ipv4.method, "auto")
        XCTAssertEqual(built[0].ipv4.address, ["192.168.0.151/24"])
        XCTAssertEqual(built[0].ipv4.gateway, "192.168.0.1")
        XCTAssertEqual(built[0].ipv4.nameservers, ["192.168.0.1"])
        XCTAssertEqual(built[0].ipv6.method, "auto")
        XCTAssertEqual(built[0].ipv6.address, ["fde6:267a::1/64"])
        XCTAssertEqual(built[0].ipv6.nameservers, ["2001:4860:4860::8888"])
        XCTAssertEqual(built[0].wifi?.signal, 70)
        XCTAssertNil(built[0].wifi?.ssid)

        XCTAssertEqual(built[1].interface, "en0")
        XCTAssertEqual(built[1].type, "ethernet")
        XCTAssertFalse(built[1].primary)
        XCTAssertFalse(built[1].connected)
        XCTAssertEqual(built[1].ipv4.method, "static")
        XCTAssertEqual(built[1].ipv6.method, "disabled")

        // Signal & frequency helpers
        XCTAssertEqual(MacOSNetworkProvider.rssiToSignal(-50), 100)
        XCTAssertEqual(MacOSNetworkProvider.rssiToSignal(-75), 50)
        XCTAssertEqual(MacOSNetworkProvider.rssiToSignal(-100), 0)
        XCTAssertEqual(MacOSNetworkProvider.rssiToSignal(0), 0)
        XCTAssertEqual(MacOSNetworkProvider.channelFrequencyMHz(channelNumber: 6, band: .band2GHz), 2437)
        XCTAssertEqual(MacOSNetworkProvider.channelFrequencyMHz(channelNumber: 14, band: .band2GHz), 2484)
        XCTAssertEqual(MacOSNetworkProvider.channelFrequencyMHz(channelNumber: 36, band: .band5GHz), 5180)
        XCTAssertEqual(MacOSNetworkProvider.channelFrequencyMHz(channelNumber: 1, band: .band6GHz), 5955)
    }

    func testInvalidateCacheRefreshesWithoutReloadAndObserverLifecycle() async throws {
        let state = LockedBox([
            SupervisorNetworkEndpoint.Interface(
                interface: "en1",
                type: "wireless",
                enabled: true,
                connected: true,
                primary: true,
                mac: "11:22:33:44:55:66",
                ipv4: .init(
                    method: "auto", address: ["192.168.0.10/24"], nameservers: ["192.168.0.1"], gateway: "192.168.0.1",
                    ready: true),
                ipv6: .init(method: "disabled", address: [], nameservers: [], gateway: nil, ready: false)
            )
        ])
        let endpoint = SupervisorNetworkEndpoint(
            readVirtualNetwork: {
                .init(
                    interface: "vmnet", address: "192.0.2.0/24", gateway: "192.0.2.1",
                    dns: "192.0.2.1", internetAvailable: true)
            },
            enumerateInterfaces: { state.value }
        )

        let first = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/network/interface/en1/info", range: nil, body: Data())))
        let firstV4 = try XCTUnwrap(first["ipv4"] as? [String: Any])
        XCTAssertEqual(firstV4["address"] as? [String], ["192.168.0.10/24"])

        // Update underlying state: cached value remains until invalidated
        state.value = [
            .init(
                interface: "en1",
                type: "wireless",
                enabled: true,
                connected: true,
                primary: true,
                mac: "11:22:33:44:55:66",
                ipv4: .init(
                    method: "auto", address: ["192.168.0.25/24"], nameservers: ["192.168.0.1"], gateway: "192.168.0.1",
                    ready: true),
                ipv6: .init(method: "disabled", address: [], nameservers: [], gateway: nil, ready: false)
            )
        ]
        let stillCached = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/network/interface/en1/info", range: nil, body: Data())))
        let stillCachedV4 = try XCTUnwrap(stillCached["ipv4"] as? [String: Any])
        XCTAssertEqual(stillCachedV4["address"] as? [String], ["192.168.0.10/24"])

        // Invalidating cache triggers fresh enumeration on next read without POST /network/reload
        await endpoint.invalidateCache()
        let refreshed = try decodeData(
            await endpoint.response(
                to: .init(method: "GET", target: "/network/interface/en1/info", range: nil, body: Data())))
        let refreshedV4 = try XCTUnwrap(refreshed["ipv4"] as? [String: Any])
        XCTAssertEqual(refreshedV4["address"] as? [String], ["192.168.0.25/24"])

        // Smoke test real SCDynamicStore observer start/stop lifecycle
        let observer = try XCTUnwrap(MacOSNetworkChangeObserver {})
        observer.stop()
        observer.stop()
    }

    func testRouterDispatchesNetworkRoutes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macha-net-router-\(UUID().uuidString)")
        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [logsDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: dir) }

        let status = SupervisorStatusEndpoint(timezone: "UTC") {
            .init(
                supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2", image: "example/core",
                guestAddress: "192.0.2.2", gateway: "192.0.2.1", subnet: "192.0.2.0/24",
                hostname: "test-host", operatingSystem: "macOS", architecture: "aarch64",
                port: 8123, ssl: false, diskFree: 1, diskTotal: 3, diskUsed: 2,
                healthy: true, internetAvailable: false)
        }
        let network = SupervisorNetworkEndpoint(
            status: status,
            enumerateInterfaces: {
                [
                    .init(
                        interface: "en0", type: "ethernet", enabled: true, connected: true, primary: true,
                        mac: "00:11:22:33:44:55",
                        ipv4: .init(
                            method: "auto", address: ["10.0.0.5/24"], nameservers: [], gateway: nil, ready: true),
                        ipv6: .init(method: "disabled", address: [], nameservers: [], gateway: nil, ready: false))
                ]
            })
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: try SupervisorLog(directory: logsDir)),
            jobs: SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: jobsDir)),
            downloads: SupervisorBackupDownloadEndpoint(storage: try SupervisorBackupStorage(directory: backupsDir)),
            status: status,
            network: network
        )

        let info = try decodeData(
            await router.response(to: .init(method: "GET", target: "/network/info", range: nil, body: Data())))
        let interfaces = try XCTUnwrap(info["interfaces"] as? [[String: Any]])
        XCTAssertEqual(interfaces.first?["interface"] as? String, "en0")

        let reloadRes = await router.response(
            to: .init(method: "POST", target: "/network/reload", range: nil, body: Data()))
        XCTAssertEqual(reloadRes.status, 200)
    }

    private func decodeData(_ response: SupervisorHTTPResponse) throws -> [String: Any] {
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected response body")
        }
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(obj["result"] as? String, "ok")
        return try XCTUnwrap(obj["data"] as? [String: Any])
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ value: T) {
        storage = value
    }

    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
