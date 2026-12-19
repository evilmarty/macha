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
                .init(interface: "vmnet", address: "192.0.2.0/24", gateway: "192.0.2.1",
                      dns: "192.0.2.1", internetAvailable: true)
            },
            enumerateInterfaces: { state.value }
        )

        // GET /network/info
        let infoRes = await endpoint.response(to: .init(method: "GET", target: "/network/info", range: nil, body: Data()))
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
        let en0 = try decodeData(await endpoint.response(to: .init(method: "GET", target: "/network/interface/en0/info", range: nil, body: Data())))
        XCTAssertEqual(en0["interface"] as? String, "en0")
        let def = try decodeData(await endpoint.response(to: .init(method: "GET", target: "/network/interface/default/info", range: nil, body: Data())))
        XCTAssertEqual(def["interface"] as? String, "en0")

        // Unknown interface returns 404
        let missing = await endpoint.response(to: .init(method: "GET", target: "/network/interface/en99/info", range: nil, body: Data()))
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
        let reloadRes = await endpoint.response(to: .init(method: "POST", target: "/network/reload", range: nil, body: Data()))
        XCTAssertEqual(reloadRes.status, 200)
        let en1 = try decodeData(await endpoint.response(to: .init(method: "GET", target: "/network/interface/en1/info", range: nil, body: Data())))
        XCTAssertEqual(en1["interface"] as? String, "en1")
    }

    func testNetworkUnsupportedMutationsAndMethods() async throws {
        let endpoint = SupervisorNetworkEndpoint(
            readVirtualNetwork: {
                .init(interface: "vmnet", address: "192.0.2.0/24", gateway: "192.0.2.1",
                      dns: "192.0.2.1", internetAvailable: false)
            },
            enumerateInterfaces: { [] }
        )

        let updateRes = await endpoint.response(to: .init(method: "POST", target: "/network/interface/en0/update", range: nil, body: Data()))
        XCTAssertEqual(updateRes.status, 400)
        let apRes = await endpoint.response(to: .init(method: "GET", target: "/network/interface/en0/accesspoints", range: nil, body: Data()))
        XCTAssertEqual(apRes.status, 400)
        let vlanRes = await endpoint.response(to: .init(method: "POST", target: "/network/interface/en0/vlan/10", range: nil, body: Data()))
        XCTAssertEqual(vlanRes.status, 400)

        let getReload = await endpoint.response(to: .init(method: "GET", target: "/network/reload", range: nil, body: Data()))
        XCTAssertEqual(getReload.status, 405)
        let postInfo = await endpoint.response(to: .init(method: "POST", target: "/network/info", range: nil, body: Data()))
        XCTAssertEqual(postInfo.status, 405)
    }

    func testRouterDispatchesNetworkRoutes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macha-net-router-\(UUID().uuidString)")
        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [logsDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: dir) }

        let status = SupervisorStatusEndpoint(timezone: "UTC") {
            .init(supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2", image: "example/core",
                  guestAddress: "192.0.2.2", gateway: "192.0.2.1", subnet: "192.0.2.0/24",
                  hostname: "test-host", operatingSystem: "macOS", architecture: "aarch64",
                  port: 8123, ssl: false, diskFree: 1, diskTotal: 3, diskUsed: 2,
                  healthy: true, internetAvailable: false)
        }
        let network = SupervisorNetworkEndpoint(status: status, enumerateInterfaces: {
            [
                .init(interface: "en0", type: "ethernet", enabled: true, connected: true, primary: true,
                      mac: "00:11:22:33:44:55",
                      ipv4: .init(method: "auto", address: ["10.0.0.5/24"], nameservers: [], gateway: nil, ready: true),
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

        let info = try decodeData(await router.response(to: .init(method: "GET", target: "/network/info", range: nil, body: Data())))
        let interfaces = try XCTUnwrap(info["interfaces"] as? [[String: Any]])
        XCTAssertEqual(interfaces.first?["interface"] as? String, "en0")

        let reloadRes = await router.response(to: .init(method: "POST", target: "/network/reload", range: nil, body: Data()))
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
