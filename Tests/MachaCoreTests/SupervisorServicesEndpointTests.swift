import Foundation
import XCTest

@testable import MachaCore

final class SupervisorServicesEndpointTests: XCTestCase {
    func testListAndSetMQTTServiceWithPersistence() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mosquitto = makeRecord(slug: "core_mosquitto", services: [.init(service: "mqtt", role: .provide)])
        let consumer = makeRecord(slug: "zigbee2mqtt", services: [.init(service: "mqtt", role: .need)])
        let unrelated = makeRecord(slug: "other_app", services: [])
        let apps = [mosquitto, consumer, unrelated]

        let endpoint = SupervisorServicesEndpoint(directory: dir, installedApps: { apps })

        // Initially unavailable, with core_mosquitto listed as provider
        let listRes = await endpoint.response(to: .init(method: "GET", target: "/services", range: nil, body: Data()))
        XCTAssertEqual(listRes.status, 200)
        let listData = try decodeData(listRes)
        let services = try XCTUnwrap(listData["services"] as? [[String: Any]])
        XCTAssertEqual(services.count, 2)
        XCTAssertEqual(services[0]["slug"] as? String, "mqtt")
        XCTAssertEqual(services[0]["available"] as? Bool, false)
        XCTAssertEqual(services[0]["providers"] as? [String], ["core_mosquitto"])
        XCTAssertEqual(services[1]["slug"] as? String, "mysql")
        XCTAssertEqual(services[1]["available"] as? Bool, false)
        XCTAssertEqual(services[1]["providers"] as? [String], [])

        // GET before enabled returns 400
        let notEnabled = await endpoint.response(
            to: .init(method: "GET", target: "/services/mqtt", range: nil, body: Data()))
        XCTAssertEqual(notEnabled.status, 400)

        // Unknown service returns 404
        let unknown = await endpoint.response(
            to: .init(method: "GET", target: "/services/redis", range: nil, body: Data()))
        XCTAssertEqual(unknown.status, 404)

        // Direct POST (non-app) and non-provider app POST are rejected
        let mqttPayload = try JSONSerialization.data(withJSONObject: [
            "host": "core-mosquitto",
            "port": 1883,
            "username": "homeassistant",
            "password": "secret",
        ])
        let directPost = await endpoint.response(
            to: .init(method: "POST", target: "/services/mqtt", range: nil, body: mqttPayload))
        XCTAssertEqual(directPost.status, 403)
        let consumerPost = await endpoint.response(
            to: .init(method: "POST", target: "/services/mqtt", range: nil, body: mqttPayload),
            appSlug: "zigbee2mqtt")
        XCTAssertEqual(consumerPost.status, 403)

        // Provider POST succeeds with defaults for ssl and protocol
        let providerPost = await endpoint.response(
            to: .init(method: "POST", target: "/services/mqtt", range: nil, body: mqttPayload),
            appSlug: "core_mosquitto")
        XCTAssertEqual(providerPost.status, 200)

        // Consumer GET succeeds and includes addon + defaults
        let getConsumer = await endpoint.response(
            to: .init(method: "GET", target: "/services/mqtt", range: nil, body: Data()),
            appSlug: "zigbee2mqtt")
        XCTAssertEqual(getConsumer.status, 200)
        let mqttData = try decodeData(getConsumer)
        XCTAssertEqual(mqttData["addon"] as? String, "core_mosquitto")
        XCTAssertEqual(mqttData["host"] as? String, "core-mosquitto")
        XCTAssertEqual(mqttData["port"] as? Int, 1883)
        XCTAssertEqual(mqttData["ssl"] as? Bool, false)
        XCTAssertEqual(mqttData["protocol"] as? String, "3.1.1")
        XCTAssertEqual(mqttData["username"] as? String, "homeassistant")
        XCTAssertEqual(mqttData["password"] as? String, "secret")

        // Unrelated app GET is rejected with 403
        let getUnrelated = await endpoint.response(
            to: .init(method: "GET", target: "/services/mqtt", range: nil, body: Data()),
            appSlug: "other_app")
        XCTAssertEqual(getUnrelated.status, 403)

        // Persists across restart
        let reloaded = SupervisorServicesEndpoint(directory: dir, installedApps: { apps })
        let reloadedGet = await reloaded.response(
            to: .init(method: "GET", target: "/services/mqtt", range: nil, body: Data()))
        XCTAssertEqual(reloadedGet.status, 200)
        let reloadedData = try decodeData(reloadedGet)
        XCTAssertEqual(reloadedData["addon"] as? String, "core_mosquitto")
    }

    func testMySQLValidationAndDeleteOwnership() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mariadb = makeRecord(slug: "core_mariadb", services: [.init(service: "mysql", role: .provide)])
        let otherProvider = makeRecord(slug: "alt_mysql", services: [.init(service: "mysql", role: .provide)])
        let endpoint = SupervisorServicesEndpoint(directory: dir, installedApps: { [mariadb, otherProvider] })

        // Missing password rejected
        let invalidBody = try JSONSerialization.data(withJSONObject: ["host": "db", "port": 3306, "username": "ha"])
        let invalidRes = await endpoint.response(
            to: .init(method: "POST", target: "/services/mysql", range: nil, body: invalidBody),
            appSlug: "core_mariadb")
        XCTAssertEqual(invalidRes.status, 400)

        // Valid mysql config
        let validBody = try JSONSerialization.data(withJSONObject: [
            "host": "core-mariadb", "port": 3306, "username": "ha", "password": "pw",
        ])
        let okRes = await endpoint.response(
            to: .init(method: "POST", target: "/services/mysql", range: nil, body: validBody),
            appSlug: "core_mariadb")
        XCTAssertEqual(okRes.status, 200)

        // Other provider cannot delete
        let wrongDelete = await endpoint.response(
            to: .init(method: "DELETE", target: "/services/mysql", range: nil, body: Data()),
            appSlug: "alt_mysql")
        XCTAssertEqual(wrongDelete.status, 403)

        // Owning provider deletes
        let ownerDelete = await endpoint.response(
            to: .init(method: "DELETE", target: "/services/mysql", range: nil, body: Data()),
            appSlug: "core_mariadb")
        XCTAssertEqual(ownerDelete.status, 200)

        // Now disabled again
        let afterDelete = await endpoint.response(
            to: .init(method: "GET", target: "/services/mysql", range: nil, body: Data()))
        XCTAssertEqual(afterDelete.status, 400)
    }

    func testAppDefinitionServicesParsing() throws {
        let valid = try SupervisorAppDefinition(
            slug: "core_mosquitto",
            configuration: [
                "arch": ["aarch64"],
                "version": "1.0.0",
                "image": "ghcr.io/home-assistant/mosquitto-{arch}",
                "services": ["mqtt:provide", "mysql:want"],
            ])
        XCTAssertEqual(
            valid.services,
            [
                .init(service: "mqtt", role: .provide),
                .init(service: "mysql", role: .want),
            ])

        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "bad_service",
                configuration: [
                    "arch": ["aarch64"],
                    "version": "1.0.0",
                    "image": "ghcr.io/home-assistant/test-{arch}",
                    "services": ["mqtt:invalid_role"],
                ]))
        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "dup_service",
                configuration: [
                    "arch": ["aarch64"],
                    "version": "1.0.0",
                    "image": "ghcr.io/home-assistant/test-{arch}",
                    "services": ["mqtt:need", "mqtt:want"],
                ]))
    }

    func testGatewayEnforcesServicesAccess() async throws {
        let provider = makeRecord(slug: "core_mosquitto", services: [.init(service: "mqtt", role: .provide)])
        let consumer = makeRecord(slug: "zigbee2mqtt", services: [.init(service: "mqtt", role: .need)])
        let endpoint = SupervisorServicesEndpoint(installedApps: { [provider, consumer] })

        let token1 = try SupervisorAppGateway.makeToken()
        let token2 = try SupervisorAppGateway.makeToken()
        let providerGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token1,
            slug: provider.slug, supervisorAPI: false,
            services: provider.declaredServices,
            servicesHandler: { req in await endpoint.response(to: req, appSlug: provider.slug) },
            handler: { _ in .error(404, "Not Found") }
        )
        defer { Task { try? await providerGateway.stop() } }
        let selectedProviderPort = await providerGateway.port
        let providerPort = try XCTUnwrap(selectedProviderPort)

        var postReq = URLRequest(url: URL(string: "http://127.0.0.1:\(providerPort)/services/mqtt")!)
        postReq.httpMethod = "POST"
        postReq.setValue(token1, forHTTPHeaderField: "X-Supervisor-Token")
        postReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        postReq.httpBody = try JSONSerialization.data(withJSONObject: ["host": "mqtt", "port": 1883])
        let (_, postResp) = try await URLSession.shared.data(for: postReq)
        XCTAssertEqual((postResp as? HTTPURLResponse)?.statusCode, 200)

        let consumerGateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token2,
            slug: consumer.slug, supervisorAPI: false,
            services: consumer.declaredServices,
            servicesHandler: { req in await endpoint.response(to: req, appSlug: consumer.slug) },
            handler: { _ in .error(404, "Not Found") }
        )
        defer { Task { try? await consumerGateway.stop() } }
        let selectedConsumerPort = await consumerGateway.port
        let consumerPort = try XCTUnwrap(selectedConsumerPort)

        var getReq = URLRequest(url: URL(string: "http://127.0.0.1:\(consumerPort)/services/mqtt")!)
        getReq.setValue(token2, forHTTPHeaderField: "X-Supervisor-Token")
        let (_, getResp) = try await URLSession.shared.data(for: getReq)
        XCTAssertEqual((getResp as? HTTPURLResponse)?.statusCode, 200)

        // Consumer cannot POST mqtt or GET mysql
        var badPost = URLRequest(url: URL(string: "http://127.0.0.1:\(consumerPort)/services/mqtt")!)
        badPost.httpMethod = "POST"
        badPost.setValue(token2, forHTTPHeaderField: "X-Supervisor-Token")
        let (_, badPostResp) = try await URLSession.shared.data(for: badPost)
        XCTAssertEqual((badPostResp as? HTTPURLResponse)?.statusCode, 403)

        var badGet = URLRequest(url: URL(string: "http://127.0.0.1:\(consumerPort)/services/mysql")!)
        badGet.setValue(token2, forHTTPHeaderField: "X-Supervisor-Token")
        let (_, badGetResp) = try await URLSession.shared.data(for: badGet)
        XCTAssertEqual((badGetResp as? HTTPURLResponse)?.statusCode, 403)
    }

    private func makeRecord(slug: String, services: [SupervisorAppServiceAccess]) -> SupervisorAppRecord {
        SupervisorAppRecord(
            slug: slug,
            image: "ghcr.io/home-assistant/test",
            imageDigest: "sha256:" + String(repeating: "a", count: 64),
            version: "1.0.0",
            options: Data("{}".utf8),
            services: services.isEmpty ? nil : services,
            state: .running
        )
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-services-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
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
