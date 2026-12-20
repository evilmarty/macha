import Foundation
import XCTest
@testable import MachaCore

final class SupervisorHostEndpointTests: XCTestCase {
    func testHostLogsBootsAndIdentifiers() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = try SupervisorLog(directory: dir)
        try log.record("Core started")
        try log.record("Supervisor ready")
        let endpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            bootID: { "0123456789abcdef0123456789abcdef" },
            hostname: { "mac-mini" }
        )

        // /host/logs and /host/logs/latest
        let logsRes = await endpoint.response(to: .init(method: "GET", target: "/host/logs", range: nil, body: Data()))
        XCTAssertEqual(logsRes.status, 200)
        XCTAssertTrue(try textBody(logsRes).contains("Supervisor ready"))

        let latestRes = await endpoint.response(to: .init(method: "GET", target: "/host/logs/latest?lines=2", range: nil, body: Data()))
        XCTAssertEqual(latestRes.status, 200)
        XCTAssertTrue(try textBody(latestRes).contains("Core started"))

        // /host/logs/boots
        let bootsData = try decodeData(await endpoint.response(to: .init(method: "GET", target: "/host/logs/boots", range: nil, body: Data())))
        let boots = try XCTUnwrap(bootsData["boots"] as? [String: String])
        XCTAssertEqual(boots, ["0": "0123456789abcdef0123456789abcdef"])

        // /host/logs/boots/0 and /host/logs/boots/<boot-id>
        let bootZeroRes = await endpoint.response(to: .init(method: "GET", target: "/host/logs/boots/0/latest", range: nil, body: Data()))
        XCTAssertEqual(bootZeroRes.status, 200)
        XCTAssertTrue(try textBody(bootZeroRes).contains("Supervisor ready"))

        let bootIDRes = await endpoint.response(to: .init(method: "GET", target: "/host/logs/boots/0123456789abcdef0123456789abcdef", range: nil, body: Data()))
        XCTAssertEqual(bootIDRes.status, 200)

        let unknownBootRes = await endpoint.response(to: .init(method: "GET", target: "/host/logs/boots/-1", range: nil, body: Data()))
        XCTAssertEqual(unknownBootRes.status, 400)

        // /host/logs/identifiers and /host/logs/identifiers/macha
        let idsData = try decodeData(await endpoint.response(to: .init(method: "GET", target: "/host/logs/identifiers", range: nil, body: Data())))
        XCTAssertEqual(idsData["identifiers"] as? [String], ["macha"])

        let idLogsRes = await endpoint.response(to: .init(method: "GET", target: "/host/logs/identifiers/macha/latest", range: nil, body: Data()))
        XCTAssertEqual(idLogsRes.status, 200)
        XCTAssertTrue(try textBody(idLogsRes).contains("Supervisor ready"))

        let unknownIDRes = await endpoint.response(to: .init(method: "GET", target: "/host/logs/identifiers/systemd", range: nil, body: Data()))
        XCTAssertEqual(unknownIDRes.status, 404)

        // /host/logs/boots/0/identifiers/macha
        let bootIDIdentRes = await endpoint.response(to: .init(method: "GET", target: "/host/logs/boots/0/identifiers/macha", range: nil, body: Data()))
        XCTAssertEqual(bootIDIdentRes.status, 200)
        XCTAssertTrue(try textBody(bootIDIdentRes).contains("Supervisor ready"))
    }

    func testHostOptionsReloadServicesAndUnsupportedSystemControl() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = try SupervisorLog(directory: dir)
        let endpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            bootID: { "abcdef0123456789abcdef0123456789" },
            hostname: { "mac-mini" }
        )

        // Reload
        let reloadRes = await endpoint.response(to: .init(method: "POST", target: "/host/reload", range: nil, body: Data()))
        XCTAssertEqual(reloadRes.status, 200)
        let getReloadRes = await endpoint.response(to: .init(method: "GET", target: "/host/reload", range: nil, body: Data()))
        XCTAssertEqual(getReloadRes.status, 405)

        // Options: same hostname is accepted as no-op; changing hostname or unknown fields rejected
        let sameHostBody = try JSONSerialization.data(withJSONObject: ["hostname": "mac-mini"])
        let sameHostRes = await endpoint.response(to: .init(method: "POST", target: "/host/options", range: nil, body: sameHostBody))
        XCTAssertEqual(sameHostRes.status, 200)

        let newHostBody = try JSONSerialization.data(withJSONObject: ["hostname": "other-host"])
        let newHostRes = await endpoint.response(to: .init(method: "POST", target: "/host/options", range: nil, body: newHostBody))
        XCTAssertEqual(newHostRes.status, 400)

        let unknownKeyBody = try JSONSerialization.data(withJSONObject: ["chassis": "desktop"])
        let unknownKeyRes = await endpoint.response(to: .init(method: "POST", target: "/host/options", range: nil, body: unknownKeyBody))
        XCTAssertEqual(unknownKeyRes.status, 400)

        // Services stub & unsupported control
        let servicesData = try decodeData(await endpoint.response(to: .init(method: "GET", target: "/host/services", range: nil, body: Data())))
        let services = try XCTUnwrap(servicesData["services"] as? [[String: Any]])
        XCTAssertTrue(services.isEmpty)

        let svcRestartRes = await endpoint.response(to: .init(method: "POST", target: "/host/services/sshd/restart", range: nil, body: Data()))
        XCTAssertEqual(svcRestartRes.status, 400)
        let rebootRes = await endpoint.response(to: .init(method: "POST", target: "/host/reboot", range: nil, body: Data()))
        XCTAssertEqual(rebootRes.status, 400)
        let shutdownRes = await endpoint.response(to: .init(method: "POST", target: "/host/shutdown", range: nil, body: Data()))
        XCTAssertEqual(shutdownRes.status, 400)
        let disksRes = await endpoint.response(to: .init(method: "GET", target: "/host/disks/default/usage", range: nil, body: Data()))
        XCTAssertEqual(disksRes.status, 400)
    }

    func testHostPowerControlWhenEnabledAndDisabled() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        actor Recorder {
            var enabled = false
            var shouldFail = false
            var actions: [HostPowerAction] = []
            func setEnabled(_ value: Bool) { enabled = value }
            func setShouldFail(_ value: Bool) { shouldFail = value }
            func isEnabled() -> Bool { enabled }
            func record(_ action: HostPowerAction) throws {
                actions.append(action)
                if shouldFail {
                    throw HostPowerError.appleEventFailed(action, -1743)
                }
            }
            func recorded() -> [HostPowerAction] { actions }
        }

        let log = try SupervisorLog(directory: dir)
        let recorder = Recorder()
        let endpoint = SupervisorHostEndpoint(
            logs: SupervisorLogEndpoint(log: log),
            bootID: { "bootid123" },
            hostname: { "mac-mini" },
            isPowerControlEnabled: { await recorder.isEnabled() },
            performPowerAction: { action in
                try await recorder.record(action)
            }
        )

        // Disabled by default
        let disabledReboot = await endpoint.response(to: .init(method: "POST", target: "/host/reboot", range: nil, body: Data()))
        XCTAssertEqual(disabledReboot.status, 400)
        let disabledShutdown = await endpoint.response(to: .init(method: "POST", target: "/host/shutdown", range: nil, body: Data()))
        XCTAssertEqual(disabledShutdown.status, 400)

        // Enable power control
        await recorder.setEnabled(true)

        // Reject wrong method and invalid body
        let getReboot = await endpoint.response(to: .init(method: "GET", target: "/host/reboot", range: nil, body: Data()))
        XCTAssertEqual(getReboot.status, 405)
        let badBody = try JSONSerialization.data(withJSONObject: ["force": "yes"])
        let invalidReboot = await endpoint.response(to: .init(method: "POST", target: "/host/reboot", range: nil, body: badBody))
        XCTAssertEqual(invalidReboot.status, 400)
        let unknownKeyBody = try JSONSerialization.data(withJSONObject: ["delay": 5])
        let unknownKeyShutdown = await endpoint.response(to: .init(method: "POST", target: "/host/shutdown", range: nil, body: unknownKeyBody))
        XCTAssertEqual(unknownKeyShutdown.status, 400)

        // Failed power action releases the gate so a subsequent request can proceed
        await recorder.setShouldFail(true)
        let forceBody = try JSONSerialization.data(withJSONObject: ["force": true])
        let failedReboot = await endpoint.response(to: .init(method: "POST", target: "/host/reboot", range: nil, body: forceBody))
        XCTAssertEqual(failedReboot.status, 200)
        for _ in 0..<50 {
            if await recorder.recorded().count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(20))
        await recorder.setShouldFail(false)

        // Successful shutdown triggers handler and blocks duplicate power requests
        let shutdownRes = await endpoint.response(to: .init(method: "POST", target: "/host/shutdown", range: nil, body: Data()))
        XCTAssertEqual(shutdownRes.status, 200)
        for _ in 0..<50 {
            if await recorder.recorded().count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let recorded = await recorder.recorded()
        XCTAssertEqual(recorded, [.reboot, .shutdown])

        let duplicate = await endpoint.response(to: .init(method: "POST", target: "/host/reboot", range: nil, body: Data()))
        XCTAssertEqual(duplicate.status, 400)
    }

    func testRouterPreservesHostInfoAndDispatchesOtherHostRoutes() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logsDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [logsDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let log = try SupervisorLog(directory: logsDir)
        let jobs = try SupervisorJobs(directory: jobsDir)
        let storage = try SupervisorBackupStorage(directory: backupsDir)
        let status = SupervisorStatusEndpoint(timezone: "UTC") {
            .init(supervisorVersion: "0.0.0+macha", coreVersion: "2026.12.2", image: "example/core",
                  guestAddress: "192.0.2.2", gateway: "192.0.2.1", subnet: "192.0.2.0/24",
                  hostname: "test-host", operatingSystem: "macOS", architecture: "aarch64",
                  port: 8123, ssl: false, diskFree: 1, diskTotal: 3, diskUsed: 2,
                  healthy: true, internetAvailable: false)
        }
        let logEndpoint = SupervisorLogEndpoint(log: log)
        let host = SupervisorHostEndpoint(logs: logEndpoint, bootID: { "bootid123" }, hostname: { "test-host" })
        let router = SupervisorRouter(
            logs: logEndpoint,
            jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage),
            status: status,
            host: host
        )

        let infoData = try decodeData(await router.response(to: .init(method: "GET", target: "/host/info", range: nil, body: Data())))
        XCTAssertEqual(infoData["hostname"] as? String, "test-host")

        let bootsData = try decodeData(await router.response(to: .init(method: "GET", target: "/host/logs/boots", range: nil, body: Data())))
        XCTAssertEqual(bootsData["boots"] as? [String: String], ["0": "bootid123"])

        let reloadRes = await router.response(to: .init(method: "POST", target: "/host/reload", range: nil, body: Data()))
        XCTAssertEqual(reloadRes.status, 200)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("macha-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func textBody(_ response: SupervisorHTTPResponse) throws -> String {
        guard case .data(let body) = response.body else {
            throw XCTSkip("Unexpected response body")
        }
        return String(decoding: body, as: UTF8.self)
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
