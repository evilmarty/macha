import CoreFoundation
import Foundation

enum SupervisorAppDefinitionError: LocalizedError {
    case invalid(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let field): "The app has invalid \(field) metadata."
        case .unsupported(let feature): "The app requires unsupported capability: \(feature)."
        }
    }
}

struct SupervisorAppDefinition: Sendable {
    let slug: String
    let image: String
    var build: SupervisorAppBuildSpec?
    let version: String
    let options: Data
    let optionsSchema: Data?
    let supervisorAPI: Bool
    let supervisorRole: SupervisorAppRole
    let homeAssistantAPI: Bool
    let authAPI: Bool
    let services: [SupervisorAppServiceAccess]
    let discovery: [String]
    let environment: [String: String]
    let ports: [SupervisorAppPort]
    let ingress: SupervisorAppIngress?
    let useInit: Bool
    let tmpfs: Bool
    let stdin: Bool
    let ulimits: [SupervisorAppUlimit]
    let journald: Bool
    let realtime: Bool
    let uart: Bool
    let audio: Bool
    let degradedCapabilities: [String]
    let machine: [String]
    let mappings: [SupervisorAppMapping]
    let bootConfig: SupervisorAppBootConfig
    let watchdogURL: String?

    /// macHA runs on macOS without a Home Assistant OS SBC machine identifier (matching `"machine": null` in Supervisor status).
    static let currentMachine: String? = nil

    init(slug: String, configuration: [String: Any], sourceDirectory: URL? = nil,
         currentCoreVersion: String = CoreVersion.minimumSupportedString,
         currentMachine: String? = SupervisorAppDefinition.currentMachine) throws {
        guard SupervisorAppRecord.validSlug(slug) else { throw SupervisorAppDefinitionError.invalid("slug") }
        guard let architectures = configuration["arch"] as? [String] else {
            throw SupervisorAppDefinitionError.invalid("architecture")
        }
        guard architectures.contains("aarch64") else {
            throw SupervisorAppDefinitionError.unsupported("architecture")
        }
        guard let version = configuration["version"] as? String, !version.isEmpty,
              version.utf8.count <= 128,
              version.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46
              }) else {
            throw SupervisorAppDefinitionError.invalid("version")
        }
        let imageName: String
        let buildSpec: SupervisorAppBuildSpec?
        if let rawImage = configuration["image"] {
            guard let template = rawImage as? String, !template.isEmpty else {
                throw SupervisorAppDefinitionError.invalid("image")
            }
            let resolved = template.replacingOccurrences(of: "{arch}", with: "aarch64")
            guard !resolved.contains("{"), !resolved.contains("}"), !resolved.contains("@"),
                  let imageLast = resolved.split(separator: "/").last, !imageLast.contains(":"),
                  resolved.utf8.count <= 800,
                  resolved.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw SupervisorAppDefinitionError.invalid("image")
            }
            imageName = resolved
            buildSpec = nil
        } else {
            guard let sourceDirectory else {
                throw SupervisorAppDefinitionError.unsupported("building images from source")
            }
            buildSpec = try SupervisorAppBuildSpec.load(from: sourceDirectory)
            imageName = "local/\(slug)"
        }
        for field in ["host_network", "host_pid", "host_ipc", "host_uts", "full_access",
                      "docker_api", "video", "gpio",
                      "devicetree", "kernel_modules", "udev"] {
            if try Self.boolean(field, in: configuration, default: false) {
                throw SupervisorAppDefinitionError.unsupported(field)
            }
        }
        var degradedCapabilities: [String] = []
        for field in ["host_dbus"] {
            if try Self.boolean(field, in: configuration, default: false) {
                degradedCapabilities.append(field)
            }
        }
        let usb = try Self.boolean("usb", in: configuration, default: false)
        if usb {
            degradedCapabilities.append("usb")
        }
        var declaresSerialDevices = false
        if let value = configuration["devices"] {
            guard let list = value as? [Any] else { throw SupervisorAppDefinitionError.invalid("devices") }
            var hasLinuxSerialDevice = false
            for entry in list {
                guard let raw = entry as? String else { throw SupervisorAppDefinitionError.invalid("devices") }
                let path = String(raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0])
                if SerialPortConfiguration.isValidDevicePath(path) || SerialPortDeviceSelection.isValidByIDPath(path) {
                    declaresSerialDevices = true
                } else if Self.isLinuxSerialDevicePath(path) {
                    declaresSerialDevices = true
                    hasLinuxSerialDevice = true
                } else {
                    throw SupervisorAppDefinitionError.unsupported("devices")
                }
            }
            if hasLinuxSerialDevice {
                degradedCapabilities.append("devices")
            }
        }
        if let value = configuration["privileged"] {
            guard let list = value as? [Any] else { throw SupervisorAppDefinitionError.invalid("privileged") }
            if !list.isEmpty { throw SupervisorAppDefinitionError.unsupported("privileged") }
        }
        let machine = try Self.validateMachine(configuration["machine"])
        guard Self.isMachineCompatible(machine, machine: currentMachine) else {
            throw SupervisorAppDefinitionError.unsupported("machine")
        }
        var discovery: [String] = []
        if let value = configuration["discovery"] {
            guard let list = value as? [String] else { throw SupervisorAppDefinitionError.invalid("discovery") }
            var seenDiscovery: Set<String> = []
            for entry in list {
                guard !entry.isEmpty, entry.utf8.count <= 128,
                      entry.utf8.allSatisfy({
                          (48...57).contains($0) || (65...90).contains($0) ||
                              (97...122).contains($0) || $0 == 45 || $0 == 95
                      }),
                      seenDiscovery.insert(entry).inserted else {
                    throw SupervisorAppDefinitionError.invalid("discovery")
                }
                discovery.append(entry)
            }
        }
        var services: [SupervisorAppServiceAccess] = []
        if let value = configuration["services"] {
            guard let list = value as? [String] else { throw SupervisorAppDefinitionError.invalid("services") }
            var seenServices: Set<String> = []
            for entry in list {
                let parts = entry.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2 else { throw SupervisorAppDefinitionError.invalid("services") }
                let serviceName = String(parts[0])
                guard SupervisorServicesEndpoint.supportedServices.contains(serviceName) else {
                    throw SupervisorAppDefinitionError.unsupported("services \(serviceName)")
                }
                guard let serviceRole = SupervisorAppServiceAccess.Role(rawValue: String(parts[1])) else {
                    throw SupervisorAppDefinitionError.invalid("services")
                }
                guard seenServices.insert(serviceName).inserted else {
                    throw SupervisorAppDefinitionError.invalid("services")
                }
                services.append(.init(service: serviceName, role: serviceRole))
            }
        }
        let ingress: SupervisorAppIngress?
        if try Self.boolean("ingress", in: configuration, default: false) {
            let stream = try Self.boolean("ingress_stream", in: configuration, default: false)
            let rawPort = configuration["ingress_port"] ?? 8099
            guard let number = rawPort as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.rounded(.towardZero) == number.doubleValue,
                  let port = UInt16(exactly: number.int64Value) else {
                throw SupervisorAppDefinitionError.invalid("ingress port")
            }
            guard configuration["ingress_entry"] == nil || configuration["ingress_entry"] is String else {
                throw SupervisorAppDefinitionError.invalid("ingress entry")
            }
            guard configuration["panel_title"] == nil || configuration["panel_title"] is String,
                  configuration["panel_icon"] == nil || configuration["panel_icon"] is String else {
                throw SupervisorAppDefinitionError.invalid("panel")
            }
            let rawEntry = configuration["ingress_entry"] as? String ?? ""
            let entry = String(rawEntry.drop(while: { $0 == "/" }))
            ingress = SupervisorAppIngress(port: port, entry: entry,
                                           admin: try Self.boolean("panel_admin", in: configuration, default: true),
                                           title: configuration["panel_title"] as? String
                                               ?? configuration["name"] as? String ?? slug,
                                           icon: configuration["panel_icon"] as? String ?? "mdi:puzzle",
                                           stream: stream,
                                           dynamicPort: port == 0)
        } else {
            ingress = nil
        }
        var mappings: [SupervisorAppMapping] = []
        if let value = configuration["map"] {
            guard let entries = value as? [Any] else {
                throw SupervisorAppDefinitionError.unsupported("map")
            }
            for entry in entries {
                let mapping: SupervisorAppMapping
                if let entry = entry as? String {
                    let parts = entry.split(separator: ":", omittingEmptySubsequences: false)
                    guard (1...2).contains(parts.count),
                          let folder = SupervisorAppMapping.Folder(rawValue: String(parts[0])),
                          parts.count == 1 || parts[1] == "ro" || parts[1] == "rw" else {
                        throw SupervisorAppDefinitionError.unsupported("map")
                    }
                    mapping = .init(folder: folder, readOnly: parts.count == 1 || parts[1] != "rw")
                } else if let entry = entry as? [String: Any],
                          Set(entry.keys).isSubset(of: ["type", "read_only", "path"]),
                          let type = entry["type"] as? String,
                          let folder = SupervisorAppMapping.Folder(rawValue: type) {
                    let readOnly = try Self.boolean("read_only", in: entry, default: true)
                    guard entry["path"] == nil || entry["path"] is String else {
                        throw SupervisorAppDefinitionError.invalid("map")
                    }
                    mapping = .init(folder: folder, readOnly: readOnly, path: entry["path"] as? String)
                } else {
                    throw SupervisorAppDefinitionError.unsupported("map")
                }
                guard !mappings.contains(where: { $0.folder == mapping.folder }),
                      SupervisorAppMapping.validDestination(mapping.destination, data: mapping.folder == .data) else {
                    throw SupervisorAppDefinitionError.invalid("map")
                }
                mappings.append(mapping)
            }
        }
        var ulimits: [SupervisorAppUlimit] = []
        if let value = configuration["ulimits"] {
            guard let limits = value as? [String: Any] else { throw SupervisorAppDefinitionError.invalid("ulimits") }
            var seenLimits: Set<String> = []
            for (rawName, rawValue) in limits.sorted(by: { $0.key < $1.key }) {
                guard let canonical = SupervisorAppUlimit.canonicalName(rawName),
                      seenLimits.insert(canonical).inserted else {
                    throw SupervisorAppDefinitionError.invalid("ulimits")
                }
                let soft: UInt64
                let hard: UInt64
                if let single = Self.nonNegativeUInt64(rawValue) {
                    soft = single
                    hard = single
                } else if let dict = rawValue as? [String: Any],
                          Set(dict.keys) == ["soft", "hard"],
                          let parsedSoft = Self.nonNegativeUInt64(dict["soft"] as Any),
                          let parsedHard = Self.nonNegativeUInt64(dict["hard"] as Any),
                          parsedSoft <= parsedHard {
                    soft = parsedSoft
                    hard = parsedHard
                } else {
                    throw SupervisorAppDefinitionError.invalid("ulimits")
                }
                ulimits.append(SupervisorAppUlimit(name: canonical, soft: soft, hard: hard))
            }
        }
        let bootConfig: SupervisorAppBootConfig
        if let rawBoot = configuration["boot"] {
            guard let text = rawBoot as? String, let parsed = SupervisorAppBootConfig(rawValue: text) else {
                throw SupervisorAppDefinitionError.invalid("boot")
            }
            bootConfig = parsed
        } else {
            bootConfig = .auto
        }
        let watchdogURL: String?
        if let rawWatchdog = configuration["watchdog"] {
            guard let text = rawWatchdog as? String, SupervisorAppWatchdog.validTemplate(text) else {
                throw SupervisorAppDefinitionError.invalid("watchdog")
            }
            watchdogURL = text
        } else {
            watchdogURL = nil
        }
        let role: SupervisorAppRole
        if let value = configuration["hassio_role"] {
            guard let value = value as? String else { throw SupervisorAppDefinitionError.invalid("hassio_role") }
            guard let parsed = SupervisorAppRole(rawValue: value) else {
                throw SupervisorAppDefinitionError.unsupported("hassio_role \(value)")
            }
            role = parsed
        } else {
            role = .default
        }
        if try !Self.boolean("supervisor_api_tcp", in: configuration, default: true) {
            throw SupervisorAppDefinitionError.unsupported("Supervisor API Unix socket")
        }
        if try !Self.boolean("homeassistant_api_proxy", in: configuration, default: true) {
            throw SupervisorAppDefinitionError.unsupported("Home Assistant API Unix socket")
        }
        if let minimum = configuration["homeassistant"] {
            guard let minimum = minimum as? String, !minimum.isEmpty,
                  minimum.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else {
                throw SupervisorAppDefinitionError.unsupported("Home Assistant version requirement")
            }
            guard minimum.compare(currentCoreVersion, options: .numeric) != .orderedDescending else {
                throw SupervisorAppDefinitionError.unsupported("Home Assistant \(minimum)")
            }
        }
        let rawOptions = configuration["options"] ?? [:] as [String: Any]
        guard rawOptions is [String: Any], JSONSerialization.isValidJSONObject(rawOptions) else {
            throw SupervisorAppDefinitionError.invalid("options")
        }
        let environment: [String: String]
        if let value = configuration["environment"] {
            guard let parsed = value as? [String: String] else {
                throw SupervisorAppDefinitionError.invalid("environment")
            }
            environment = parsed
        } else {
            environment = [:]
        }
        var ports: [SupervisorAppPort] = []
        if let value = configuration["ports"] {
            guard let mapping = value as? [String: Any] else { throw SupervisorAppDefinitionError.invalid("ports") }
            for (name, value) in mapping.sorted(by: { $0.key < $1.key }) {
                let parts = name.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2, let guest = UInt16(parts[0]), guest > 0 else {
                    throw SupervisorAppDefinitionError.invalid("ports")
                }
                guard let transport = SupervisorAppPort.Transport(rawValue: String(parts[1])) else {
                    throw SupervisorAppDefinitionError.unsupported("port protocol \(parts[1])")
                }
                if value is NSNull { continue }
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.rounded(.towardZero) == number.doubleValue,
                      let host = UInt16(exactly: number.int64Value), host > 0 else {
                    throw SupervisorAppDefinitionError.invalid("ports")
                }
                ports.append(SupervisorAppPort(host: host, guest: guest, transport: transport))
            }
        }
        if let ingress, ingress.port > 0,
           ports.contains(where: { $0.transport == .tcp && $0.guest == ingress.port }) {
            throw SupervisorAppDefinitionError.unsupported("exposing an ingress port")
        }
        self.slug = slug
        self.image = "\(imageName):\(version)"
        self.build = buildSpec
        self.version = version
        options = try JSONSerialization.data(withJSONObject: rawOptions, options: [.sortedKeys])
        if let schema = configuration["schema"] {
            if let number = schema as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID(), !number.boolValue {
                optionsSchema = nil
            } else {
                guard schema is [String: Any], JSONSerialization.isValidJSONObject(schema) else {
                    throw SupervisorAppDefinitionError.invalid("options schema")
                }
                optionsSchema = try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])
            }
        } else {
            optionsSchema = nil
        }
        supervisorAPI = try Self.boolean("hassio_api", in: configuration, default: false)
        supervisorRole = role
        homeAssistantAPI = try Self.boolean("homeassistant_api", in: configuration, default: false)
        authAPI = try Self.boolean("auth_api", in: configuration, default: false)
        self.services = services
        self.discovery = discovery
        self.environment = environment
        self.ports = ports
        self.ingress = ingress
        useInit = try Self.boolean("init", in: configuration, default: true)
        tmpfs = try Self.boolean("tmpfs", in: configuration, default: false)
        stdin = try Self.boolean("stdin", in: configuration, default: false)
        self.ulimits = ulimits
        journald = try Self.boolean("journald", in: configuration, default: false)
        realtime = try Self.boolean("realtime", in: configuration, default: false)
        let manifestUART = try Self.boolean("uart", in: configuration, default: false)
        uart = manifestUART || usb || declaresSerialDevices
        audio = try Self.boolean("audio", in: configuration, default: false)
        self.degradedCapabilities = degradedCapabilities
        self.machine = machine
        self.mappings = mappings
        self.bootConfig = bootConfig
        self.watchdogURL = watchdogURL
        guard SupervisorAppRegistry.valid(record(imageDigest: "sha256:" + String(repeating: "0", count: 64))) else {
            throw SupervisorAppDefinitionError.invalid("runtime configuration")
        }
    }

    func rebuilding() -> SupervisorAppDefinition {
        var copy = self
        copy.build?.forceRebuild = true
        return copy
    }

    func record(imageDigest: String, dynamicIngressPort: UInt16? = nil) -> SupervisorAppRecord {
        let resolvedIngress: SupervisorAppIngress? = ingress.map { info in
            guard info.dynamicPort else { return info }
            let port = dynamicIngressPort ?? Self.allocateIngressPort(
                excluding: Set(ports.filter { $0.transport == .tcp }.map(\.guest))
            )
            return SupervisorAppIngress(port: port, entry: info.entry, admin: info.admin,
                                        title: info.title, icon: info.icon,
                                        stream: info.stream ?? false, dynamicPort: true, panel: info.panel)
        }
        return SupervisorAppRecord(slug: slug, image: image, imageDigest: imageDigest, version: version, options: options,
                                   optionsSchema: optionsSchema, supervisorAPI: supervisorAPI, supervisorRole: supervisorRole,
                                   homeAssistantAPI: homeAssistantAPI, authAPI: authAPI ? true : nil,
                                   services: services.isEmpty ? nil : services,
                                   discovery: discovery.isEmpty ? nil : discovery,
                                   environment: environment, ports: ports, ingress: resolvedIngress,
                                   useInit: useInit, tmpfs: tmpfs, stdin: stdin, ulimits: ulimits,
                                   journald: journald, realtime: realtime ? true : nil,
                                   uart: uart ? true : nil,
                                   audio: audio ? true : nil, mappings: mappings,
                                   boot: bootConfig == .auto ? .auto : .manual,
                                   bootConfig: bootConfig,
                                   watchdogURL: watchdogURL,
                                   state: .stopped)
    }

    static func allocateIngressPort(excluding used: Set<UInt16>, preferred: UInt16? = nil) -> UInt16 {
        if let preferred, SupervisorAppIngress.dynamicPortRange.contains(preferred), !used.contains(preferred) {
            return preferred
        }
        for port in SupervisorAppIngress.dynamicPortRange where !used.contains(port) {
            return port
        }
        return SupervisorAppIngress.dynamicPortRange.lowerBound
    }

    static func validateMachine(_ value: Any?) throws -> [String] {
        guard let value else { return [] }
        guard let list = value as? [String] else {
            throw SupervisorAppDefinitionError.invalid("machine")
        }
        for entry in list {
            let name = entry.hasPrefix("!") ? entry.dropFirst() : entry[...]
            guard !name.isEmpty, name.utf8.count <= 128,
                  name.utf8.allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) ||
                          (97...122).contains($0) || $0 == 45 || $0 == 95
                  }) else {
                throw SupervisorAppDefinitionError.invalid("machine")
            }
        }
        return list
    }

    static func isMachineCompatible(_ rules: [String], machine: String? = currentMachine) -> Bool {
        guard !rules.isEmpty else { return true }
        var allowlist: Set<String> = []
        var exclusions: Set<String> = []
        for entry in rules {
            if entry.hasPrefix("!") {
                exclusions.insert(String(entry.dropFirst()))
            } else {
                allowlist.insert(entry)
            }
        }
        if let machine, exclusions.contains(machine) {
            return false
        }
        if !allowlist.isEmpty {
            guard let machine, allowlist.contains(machine) else {
                return false
            }
        }
        return true
    }

    static func isMachineCompatible(in configuration: [String: Any], machine: String? = currentMachine) -> Bool {
        guard let rules = try? validateMachine(configuration["machine"]) else { return false }
        return isMachineCompatible(rules, machine: machine)
    }

    private static func isLinuxSerialDevicePath(_ path: String) -> Bool {
        let prefixes = ["/dev/ttyUSB", "/dev/ttyACM", "/dev/ttyAMA", "/dev/ttyS"]
        guard let prefix = prefixes.first(where: { path.hasPrefix($0) }),
              path.utf8.count <= 128 else {
            return false
        }
        let suffix = path.dropFirst(prefix.count)
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return false
        }
        return true
    }

    private static func boolean(_ key: String, in configuration: [String: Any], default fallback: Bool) throws -> Bool {
        guard let value = configuration[key] else { return fallback }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw SupervisorAppDefinitionError.invalid(key)
        }
        return number.boolValue
    }

    private static func nonNegativeUInt64(_ value: Any) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              number.doubleValue.rounded(.towardZero) == number.doubleValue,
              number.doubleValue >= 0 else { return nil }
        return UInt64(exactly: number.int64Value) ?? (number.uint64Value)
    }
}
