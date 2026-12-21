import Containerization
import Foundation
import XCTest

@testable import MachaCore

final class SupervisorAppDefinitionTests: XCTestCase {
    func testSharedFolderMappingsRespectRequestedPermissions() throws {
        let definition = try SupervisorAppDefinition(
            slug: "core_example",
            configuration: [
                "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
                "map": ["share:rw", "media", "ssl:ro", "all_app_configs:rw", "backup:rw"],
            ])
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        XCTAssertEqual(
            record.mappings ?? [],
            [
                .init(folder: .share, readOnly: false),
                .init(folder: .media, readOnly: true),
                .init(folder: .ssl, readOnly: true),
                .init(folder: .allAppConfigs, readOnly: false),
                .init(folder: .backup, readOnly: false),
            ])
        XCTAssertEqual(try JSONDecoder().decode(SupervisorAppRecord.self, from: JSONEncoder().encode(record)), record)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        old.removeValue(forKey: "mappings")
        let decoded = try JSONDecoder().decode(
            SupervisorAppRecord.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(decoded.mappings)
    }

    func testCoreConfigurationMappings() throws {
        for value in ["config:rw", "homeassistant_config:rw"] {
            let definition = try SupervisorAppDefinition(
                slug: "core_example",
                configuration: [
                    "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app", "map": [value],
                ])
            XCTAssertEqual(definition.mappings.count, 1)
            XCTAssertFalse(definition.mappings[0].readOnly)
        }
    }

    func testMappingsRequestedByFileEditorAndGitPull() throws {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]
        for entries in [
            ["all_app_configs:rw", "backup:rw", "homeassistant_config:rw", "media:rw", "share:rw", "ssl:rw"],
            ["config:rw"],
        ] {
            var configuration = base
            configuration["map"] = entries
            let definition = try SupervisorAppDefinition(slug: "core_example", configuration: configuration)
            XCTAssertEqual(definition.mappings.count, entries.count)
            XCTAssertTrue(definition.mappings.allSatisfy { !$0.readOnly })
        }
    }

    func testIngressMetadataAndUnsafePortExposure() throws {
        let base: [String: Any] = [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app", "ingress": true,
        ]
        let definition = try SupervisorAppDefinition(slug: "core_editor", configuration: base)
        XCTAssertEqual(definition.ingress, .init(port: 8099, entry: "", admin: true, title: "core_editor"))
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        XCTAssertEqual(
            try PropertyListDecoder().decode(
                SupervisorAppRecord.self,
                from: PropertyListEncoder().encode(record)), record)
        for (key, value) in [
            ("ingress_port", -1 as Any), ("ingress_stream", "true" as Any),
            ("ingress_entry", "../other" as Any), ("ports", ["8099/tcp": 8080] as Any),
            ("panel_title", 42 as Any), ("panel_icon", "" as Any),
        ] {
            var invalid = base
            invalid[key] = value
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_editor", configuration: invalid), key)
        }
        var streaming = base
        streaming["ingress_stream"] = true
        streaming["ingress_entry"] = "/ui"
        let streamed = try SupervisorAppDefinition(slug: "core_editor", configuration: streaming)
            .record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        XCTAssertEqual(streamed.ingress?.stream, true)
        XCTAssertEqual(streamed.ingress?.entry, "ui")
        XCTAssertEqual(
            try PropertyListDecoder().decode(
                SupervisorAppRecord.self,
                from: PropertyListEncoder().encode(streamed)), streamed)
    }

    func testSchemaFalseIsTreatedAsNoSchema() throws {
        let definition = try SupervisorAppDefinition(
            slug: "core_example",
            configuration: [
                "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app", "schema": false,
            ])
        XCTAssertNil(definition.optionsSchema)
        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "core_example",
                configuration: [
                    "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app", "schema": true,
                ]))
    }

    func testObjectMappingsAndAliases() throws {
        let definition = try SupervisorAppDefinition(
            slug: "core_example",
            configuration: [
                "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
                "map": [
                    ["type": "share", "read_only": false, "path": "/mnt/shared"],
                    ["type": "app_config"],
                    ["type": "all_addon_configs"],
                ],
            ])
        XCTAssertEqual(
            definition.mappings,
            [
                .init(folder: .share, readOnly: false, path: "/mnt/shared"),
                .init(folder: .appConfig, readOnly: true),
                .init(folder: .allAddonConfigs, readOnly: true),
            ])
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        XCTAssertEqual(try JSONDecoder().decode(SupervisorAppRecord.self, from: JSONEncoder().encode(record)), record)
        let data = try SupervisorAppDefinition(
            slug: "core_example",
            configuration: [
                "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
                "map": [["type": "data", "path": "/persistent"]],
            ])
        XCTAssertEqual(data.mappings.first?.destination, "/persistent")
    }

    func testRejectsUnsafeMappingDestinations() {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]
        for path in ["/", "relative", "/mnt/../data", "/data", "/proc/test", "/mnt//shared"] {
            var configuration = base
            configuration["map"] = [["type": "share", "path": path]]
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_example", configuration: configuration), path)
        }
        var collision = base
        collision["map"] = [
            ["type": "data", "path": "/persistent"],
            ["type": "share", "path": "/persistent/child"],
        ]
        XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_example", configuration: collision))
    }

    func testRejectsMalformedAndUnsupportedFolderMappings() {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]
        for value in [["share:bad"], ["share", "share:rw"], ["../share:rw"]] {
            var configuration = base
            configuration["map"] = value
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_example", configuration: configuration))
        }
    }

    func testResolvesImageOptionsPermissionsAndPorts() throws {
        let definition = try SupervisorAppDefinition(
            slug: "core_example",
            configuration: [
                "version": "1.2.3", "arch": ["aarch64"], "image": "ghcr.io/example/{arch}-app",
                "options": ["enabled": true], "hassio_api": true, "homeassistant_api": true,
                "environment": ["EXAMPLE": "enabled"], "ports": ["1234/tcp": 4321, "1235/tcp": NSNull()],
            ])
        XCTAssertEqual(definition.image, "ghcr.io/example/aarch64-app:1.2.3")
        XCTAssertEqual(definition.ports, [.init(host: 4321, guest: 1234)])
        XCTAssertEqual(definition.environment["EXAMPLE"], "enabled")
        XCTAssertTrue(definition.supervisorAPI)
        XCTAssertTrue(definition.homeAssistantAPI)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: definition.options) as? [String: Bool],
            ["enabled": true])
    }

    func testHomeAssistantRoleIsPersistedAndOldRecordsDefaultToLeastPrivilege() throws {
        let definition = try SupervisorAppDefinition(
            slug: "core_example",
            configuration: [
                "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
                "hassio_api": true, "hassio_role": "homeassistant",
            ])
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        XCTAssertEqual(record.supervisorRole, .homeassistant)
        let encoded = try JSONEncoder().encode(record)
        XCTAssertEqual(try JSONDecoder().decode(SupervisorAppRecord.self, from: encoded), record)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        old.removeValue(forKey: "supervisorRole")
        let decoded = try JSONDecoder().decode(
            SupervisorAppRecord.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(decoded.supervisorRole)
    }

    func testRejectsUnsupportedCapabilitiesAndInvalidPortMappings() throws {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]
        for (field, value) in [
            ("host_network", true as Any), ("devices", ["/dev/tty0"] as Any),
            ("map", ["unknown"] as Any), ("hassio_role", "superuser" as Any),
            ("ports", ["53/sctp": 53] as Any), ("homeassistant_api_proxy", false as Any),
        ] {
            var config = base
            config[field] = value
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: config), field)
        }
        for (rawRole, expected) in [
            ("default", SupervisorAppRole.default),
            ("homeassistant", .homeassistant),
            ("backup", .backup),
            ("manager", .manager),
            ("admin", .admin),
        ] {
            var config = base
            config["hassio_role"] = rawRole
            let def = try SupervisorAppDefinition(slug: "core_test", configuration: config)
            XCTAssertEqual(def.supervisorRole, expected)
        }
        var invalid = base
        invalid["ports"] = ["1234/tcp": true]
        XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: invalid))
        invalid = base
        invalid["environment"] = ["SUPERVISOR_TOKEN": "override"]
        XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: invalid))
        for key in ["SUPERVISOR_API", "SUPERVISOR_SOCKET"] {
            invalid["environment"] = [key: "override"]
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: invalid))
        }
    }

    func testSSHAppDegradedCapabilitiesAndLocalAppsMapping() throws {
        let definition = try SupervisorAppDefinition(
            slug: "core_ssh",
            configuration: [
                "version": "10.6.0", "arch": ["aarch64", "amd64"],
                "image": "ghcr.io/home-assistant/app-ssh",
                "audio": true, "hassio_api": true, "hassio_role": "manager",
                "host_dbus": true, "ingress": true, "init": false, "uart": true,
                "map": [
                    "local_apps:rw", "all_app_configs:rw", "backup:rw",
                    "homeassistant_config:rw", "media:rw", "share:rw", "ssl:rw",
                ],
                "ports": ["22/tcp": NSNull()],
            ])
        XCTAssertEqual(definition.degradedCapabilities, ["host_dbus"])
        XCTAssertTrue(definition.uart)
        XCTAssertTrue(definition.audio)
        XCTAssertTrue(definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64)).usesAudio)
        XCTAssertEqual(definition.mappings.first, .init(folder: .localApps, readOnly: false))
        XCTAssertEqual(definition.mappings.first?.destination, "/local_apps")

        let legacy = try SupervisorAppDefinition(
            slug: "core_legacy",
            configuration: [
                "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
                "map": ["addons:rw"],
            ])
        XCTAssertEqual(legacy.mappings, [.init(folder: .addons, readOnly: false)])
        XCTAssertEqual(legacy.mappings.first?.destination, "/addons")
        XCTAssertTrue(legacy.degradedCapabilities.isEmpty)
        XCTAssertFalse(legacy.uart)
        XCTAssertFalse(legacy.audio)
        XCTAssertFalse(legacy.record(imageDigest: "sha256:" + String(repeating: "a", count: 64)).usesAudio)

        for field in ["host_dbus", "audio", "uart"] {
            XCTAssertThrowsError(
                try SupervisorAppDefinition(
                    slug: "core_test",
                    configuration: [
                        "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
                        field: "true",
                    ]), field)
        }
    }

    func testUSBCapabilityAndSerialDevicesCompatibility() throws {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]

        var usbConfig = base
        usbConfig["usb"] = true
        let usbDef = try SupervisorAppDefinition(slug: "core_zwave", configuration: usbConfig)
        XCTAssertTrue(usbDef.uart)
        XCTAssertEqual(usbDef.degradedCapabilities, ["usb"])

        var linuxSerialConfig = base
        linuxSerialConfig["devices"] = ["/dev/ttyUSB0:rwm", "/dev/ttyACM0"]
        let linuxSerialDef = try SupervisorAppDefinition(slug: "core_zigbee", configuration: linuxSerialConfig)
        XCTAssertTrue(linuxSerialDef.uart)
        XCTAssertEqual(linuxSerialDef.degradedCapabilities, ["devices"])

        var macSerialConfig = base
        macSerialConfig["devices"] = [
            "/dev/cu.usbserial-1410",
            "/dev/serial/by-id/usb-Nabu_Casa_SkyConnect-if00",
        ]
        let macSerialDef = try SupervisorAppDefinition(slug: "core_serial", configuration: macSerialConfig)
        XCTAssertTrue(macSerialDef.uart)
        XCTAssertTrue(macSerialDef.degradedCapabilities.isEmpty)

        for unsupportedDevice in ["/dev/video0", "/dev/dri/card0", "/dev/bus/usb"] {
            var badConfig = base
            badConfig["devices"] = [unsupportedDevice]
            XCTAssertThrowsError(
                try SupervisorAppDefinition(slug: "core_bad", configuration: badConfig),
                unsupportedDevice
            )
        }
    }

    func testRejectsUnsupportedImageAndArchitecture() {
        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "core_test",
                configuration: [
                    "version": "1", "arch": ["amd64"], "image": "ghcr.io/example/app",
                ]))
        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "core_test",
                configuration: [
                    "version": "1", "arch": ["aarch64"],
                ]))
        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "core_test",
                configuration: [
                    "version": "1", "arch": ["aarch64"], "image": "/",
                ]))
    }

    func testBootConfigAndWatchdogURLParsing() throws {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]
        let defaultDef = try SupervisorAppDefinition(slug: "core_test", configuration: base)
        XCTAssertEqual(defaultDef.bootConfig, .auto)
        XCTAssertEqual(defaultDef.record(imageDigest: "sha256:" + String(repeating: "a", count: 64)).boot, .auto)
        XCTAssertNil(defaultDef.watchdogURL)

        var manualConfig = base
        manualConfig["boot"] = "manual"
        let manualDef = try SupervisorAppDefinition(slug: "core_test", configuration: manualConfig)
        XCTAssertEqual(manualDef.bootConfig, .manual)
        XCTAssertEqual(manualDef.record(imageDigest: "sha256:" + String(repeating: "a", count: 64)).boot, .manual)

        var manualOnlyConfig = base
        manualOnlyConfig["boot"] = "manual_only"
        let manualOnlyDef = try SupervisorAppDefinition(slug: "core_test", configuration: manualOnlyConfig)
        XCTAssertEqual(manualOnlyDef.bootConfig, .manualOnly)
        XCTAssertEqual(manualOnlyDef.record(imageDigest: "sha256:" + String(repeating: "a", count: 64)).boot, .manual)

        for template in [
            "http://[HOST]:[PORT:8080]/health",
            "https://[HOST]:[PORT:ingress]/ready",
            "tcp://[HOST]:[PORT:1883]",
        ] {
            var config = base
            config["watchdog"] = template
            let parsed = try SupervisorAppDefinition(slug: "core_test", configuration: config)
            XCTAssertEqual(parsed.watchdogURL, template)
        }

        for invalidBoot in ["always", 123] as [Any] {
            var config = base
            config["boot"] = invalidBoot
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: config))
        }
        for invalidWatchdog in ["", "ftp://[HOST]:21", "tcp://[HOST]", "http://[HOST]:[PORT:0]", 42] as [Any] {
            var config = base
            config["watchdog"] = invalidWatchdog
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: config))
        }
    }

    func testDynamicIngressPortAndUDPPortMappings() throws {
        let definition = try SupervisorAppDefinition(
            slug: "core_dns",
            configuration: [
                "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/dns",
                "ingress": true, "ingress_port": 0,
                "ports": ["53/tcp": 5353, "53/udp": 5353, "853/tcp": NSNull()],
            ])
        XCTAssertEqual(definition.ingress?.dynamicPort, true)
        XCTAssertEqual(
            definition.ports,
            [
                .init(host: 5353, guest: 53, transport: .tcp),
                .init(host: 5353, guest: 53, transport: .udp),
            ])
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        let port = try XCTUnwrap(record.ingress?.port)
        XCTAssertTrue(SupervisorAppIngress.dynamicPortRange.contains(port))
        XCTAssertEqual(record.ingress?.dynamicPort, true)
    }

    func testContainerCapabilitiesTmpfsStdinUlimitsAndJournald() throws {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]
        var config = base
        config["tmpfs"] = true
        config["stdin"] = true
        config["journald"] = true
        config["ulimits"] = [
            "nofile": 4096,
            "memlock": ["soft": 1024, "hard": 2048],
            "RLIMIT_NPROC": 512,
        ]
        let definition = try SupervisorAppDefinition(slug: "core_caps", configuration: config)
        XCTAssertTrue(definition.tmpfs)
        XCTAssertTrue(definition.stdin)
        XCTAssertTrue(definition.journald)
        XCTAssertEqual(
            definition.ulimits,
            [
                SupervisorAppUlimit(name: "RLIMIT_NPROC", soft: 512, hard: 512),
                SupervisorAppUlimit(name: "RLIMIT_MEMLOCK", soft: 1024, hard: 2048),
                SupervisorAppUlimit(name: "RLIMIT_NOFILE", soft: 4096, hard: 4096),
            ])
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        XCTAssertEqual(
            try PropertyListDecoder().decode(
                SupervisorAppRecord.self,
                from: PropertyListEncoder().encode(record)), record)

        // Invalid ulimits cases
        let invalidUlimits: [[String: Any]] = [
            ["unknown_limit": 100],
            ["nofile": -1],
            ["nofile": true],
            ["nofile": ["soft": 2048, "hard": 1024]],
            ["nofile": ["soft": 1024]],
            ["nofile": 1024, "RLIMIT_NOFILE": 2048],
        ]
        for bad in invalidUlimits {
            var invalid = base
            invalid["ulimits"] = bad
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_caps", configuration: invalid))
        }
    }

    func testMachineCompatibilityFiltering() throws {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]

        // Empty or omitted machine list is compatible
        let omitted = try SupervisorAppDefinition(slug: "core_test", configuration: base)
        XCTAssertEqual(omitted.machine, [])

        var empty = base
        empty["machine"] = [String]()
        XCTAssertEqual(try SupervisorAppDefinition(slug: "core_test", configuration: empty).machine, [])

        // Exclusion-only lists that do not exclude macHA are accepted
        var exclusionsOnly = base
        exclusionsOnly["machine"] = ["!raspberrypi3", "!armv7"]
        let excludedDef = try SupervisorAppDefinition(slug: "core_test", configuration: exclusionsOnly)
        XCTAssertEqual(excludedDef.machine, ["!raspberrypi3", "!armv7"])

        // Hardware-specific allowlists and mixed allowlist + exclusion are rejected when macHA has no SBC machine ID
        for rules in [
            ["raspberrypi4-64"],
            ["raspberrypi4-64", "odroid-n2"],
            ["raspberrypi4-64", "!raspberrypi3"],
        ] {
            var config = base
            config["machine"] = rules
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: config))
        }

        // Explicit machine evaluation supports allowlists and exclusion precedence
        var rpiOnly = base
        rpiOnly["machine"] = ["raspberrypi4-64"]
        XCTAssertNoThrow(
            try SupervisorAppDefinition(
                slug: "core_test", configuration: rpiOnly,
                currentMachine: "raspberrypi4-64"))
        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "core_test", configuration: rpiOnly,
                currentMachine: "raspberrypi3"))

        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "core_test", configuration: exclusionsOnly,
                currentMachine: "raspberrypi3"))
        XCTAssertNoThrow(
            try SupervisorAppDefinition(
                slug: "core_test", configuration: exclusionsOnly,
                currentMachine: "raspberrypi4-64"))

        var conflicting = base
        conflicting["machine"] = ["raspberrypi4-64", "!raspberrypi4-64"]
        XCTAssertThrowsError(
            try SupervisorAppDefinition(
                slug: "core_test", configuration: conflicting,
                currentMachine: "raspberrypi4-64"))

        // Invalid machine metadata is rejected
        for invalid in [
            "raspberrypi4-64" as Any,
            [123] as Any,
            [""] as Any,
            ["!"] as Any,
            ["!!raspberrypi3"] as Any,
            ["rpi 4"] as Any,
        ] {
            var config = base
            config["machine"] = invalid
            XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_test", configuration: config))
        }
    }

    func testRealtimeDefinitionRecordAndProcessConfiguration() throws {
        let base: [String: Any] = ["version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"]
        let digest = "sha256:" + String(repeating: "a", count: 64)

        let defaultDef = try SupervisorAppDefinition(slug: "core_rt", configuration: base)
        XCTAssertFalse(defaultDef.realtime)
        let defaultRecord = defaultDef.record(imageDigest: digest)
        XCTAssertNil(defaultRecord.realtime)
        XCTAssertFalse(defaultRecord.usesRealtime)

        var defaultProcess = LinuxProcessConfiguration()
        try SupervisorAppVMFactory.applyProcessLimitsAndCapabilities(to: &defaultProcess, for: defaultRecord)
        XCTAssertFalse(defaultProcess.capabilities.bounding.contains(.sysNice))
        XCTAssertFalse(defaultProcess.capabilities.effective.contains(.sysNice))
        XCTAssertFalse(defaultProcess.capabilities.permitted.contains(.sysNice))
        XCTAssertTrue(defaultProcess.rlimits.isEmpty)

        var rtConfig = base
        rtConfig["realtime"] = true
        let rtDef = try SupervisorAppDefinition(slug: "core_rt", configuration: rtConfig)
        XCTAssertTrue(rtDef.realtime)
        XCTAssertTrue(rtDef.degradedCapabilities.isEmpty)
        let rtRecord = rtDef.record(imageDigest: digest)
        XCTAssertEqual(rtRecord.realtime, true)
        XCTAssertTrue(rtRecord.usesRealtime)
        XCTAssertEqual(
            try PropertyListDecoder().decode(
                SupervisorAppRecord.self,
                from: PropertyListEncoder().encode(rtRecord)), rtRecord)

        // Legacy records without a `realtime` key decode as false.
        var legacyJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(rtRecord)) as? [String: Any])
        legacyJSON.removeValue(forKey: "realtime")
        let legacyDecoded = try JSONDecoder().decode(
            SupervisorAppRecord.self,
            from: JSONSerialization.data(withJSONObject: legacyJSON))
        XCTAssertFalse(legacyDecoded.usesRealtime)

        var rtProcess = LinuxProcessConfiguration()
        try SupervisorAppVMFactory.applyProcessLimitsAndCapabilities(to: &rtProcess, for: rtRecord)
        XCTAssertTrue(rtProcess.capabilities.bounding.contains(.sysNice))
        XCTAssertTrue(rtProcess.capabilities.effective.contains(.sysNice))
        XCTAssertTrue(rtProcess.capabilities.permitted.contains(.sysNice))
        XCTAssertEqual(
            rtProcess.rlimits,
            [
                LinuxRLimit(kind: .realtimePriority, hard: 99, soft: 90),
                LinuxRLimit(kind: .lockedMemory, hard: 128 * 1024 * 1024, soft: 128 * 1024 * 1024),
            ])

        // Explicit ulimits override realtime defaults without duplicating kinds.
        var overrideConfig = rtConfig
        overrideConfig["ulimits"] = [
            "rtprio": ["soft": 50, "hard": 80],
            "rttime": 200_000,
            "nofile": 4096,
        ]
        let overrideRecord = try SupervisorAppDefinition(slug: "core_rt", configuration: overrideConfig)
            .record(imageDigest: digest)
        var overrideProcess = LinuxProcessConfiguration()
        try SupervisorAppVMFactory.applyProcessLimitsAndCapabilities(to: &overrideProcess, for: overrideRecord)
        XCTAssertEqual(
            overrideProcess.rlimits,
            [
                LinuxRLimit(kind: .lockedMemory, hard: 128 * 1024 * 1024, soft: 128 * 1024 * 1024),
                LinuxRLimit(kind: .openFiles, hard: 4096, soft: 4096),
                LinuxRLimit(kind: .realtimePriority, hard: 80, soft: 50),
                LinuxRLimit(kind: .realtimeTimeout, hard: 200_000, soft: 200_000),
            ])

        // Non-boolean realtime values are rejected.
        var badConfig = base
        badConfig["realtime"] = "yes"
        XCTAssertThrowsError(try SupervisorAppDefinition(slug: "core_rt", configuration: badConfig))
    }
}
