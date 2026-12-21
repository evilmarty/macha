import Containerization
import Foundation

enum GuestSpecificationError: LocalizedError, Equatable {
    case invalidIdentifier
    case invalidImage
    case invalidProcess
    case invalidResources
    case invalidMount(String)
    case invalidSerialPort(String)
    case invalidNetwork

    var errorDescription: String? {
        switch self {
        case .invalidIdentifier:
            "The guest identifier is invalid."
        case .invalidImage:
            "The guest image is invalid."
        case .invalidProcess:
            "The guest process configuration is invalid."
        case .invalidResources:
            "The guest resource configuration is invalid."
        case .invalidMount(let destination):
            "The guest mount destination \(destination) is invalid."
        case .invalidSerialPort(let path):
            "The guest serial port \(path) is invalid."
        case .invalidNetwork:
            "The guest network configuration is invalid."
        }
    }
}

struct GuestResources: Sendable, Equatable {
    let cpus: UInt16
    let memoryBytes: UInt64

    init(cpus: UInt16, memoryBytes: UInt64) {
        self.cpus = cpus
        self.memoryBytes = memoryBytes
    }
}

enum GuestOutput: Sendable {
    case discard
    case writer(@Sendable (Data) throws -> Void)
}

enum GuestSocketDirection: Sendable, Equatable {
    case into
    case outOf
}

struct GuestSocketSpecification: Sendable, Equatable {
    let source: URL
    let destination: URL
    let mode: UInt16
    let direction: GuestSocketDirection

    init(source: URL, destination: URL, mode: UInt16 = 0o600,
         direction: GuestSocketDirection) {
        self.source = source
        self.destination = destination
        self.mode = mode
        self.direction = direction
    }
}

struct GuestProcessSpecification: Sendable {
    let arguments: [String]
    let environment: [String: String]
    let hostname: String
    let useInit: Bool
    let dropNetAdmin: Bool
    let stdout: GuestOutput
    let stderr: GuestOutput

    init(arguments: [String], environment: [String: String] = [:], hostname: String,
         useInit: Bool = true, dropNetAdmin: Bool = false,
         stdout: GuestOutput = .discard, stderr: GuestOutput = .discard) {
        self.arguments = arguments
        self.environment = environment
        self.hostname = hostname
        self.useInit = useInit
        self.dropNetAdmin = dropNetAdmin
        self.stdout = stdout
        self.stderr = stderr
    }
}

enum GuestMountSpecification: Sendable, Equatable {
    case share(source: String, destination: String, readOnly: Bool = false)
    case block(source: String, destination: String, format: String)
}

struct GuestNetworkSpecification: Sendable, Equatable {
    let identifierPrefix: String
    let dnsEnabled: Bool
    let gatewayEnvironmentKey: String?
    let isolated: Bool

    init(identifierPrefix: String, dnsEnabled: Bool = true, gatewayEnvironmentKey: String? = nil,
         isolated: Bool = false) {
        self.identifierPrefix = identifierPrefix
        self.dnsEnabled = dnsEnabled
        self.gatewayEnvironmentKey = gatewayEnvironmentKey
        self.isolated = isolated
    }
}

struct GuestSerialPortSpecification: Sendable {
    let devicePath: String
    let baudRate: UInt32
    let guestAliases: [String]
    let optional: Bool
    let onDisconnect: (@Sendable (String, String) -> Void)?
    let onReconnect: (@Sendable (String) -> Void)?
    let onError: (@Sendable (String, String) -> Void)?

    init(
        devicePath: String,
        baudRate: UInt32 = SerialPortConfiguration.defaultBaudRate,
        guestAliases: [String] = [],
        optional: Bool = false,
        onDisconnect: (@Sendable (String, String) -> Void)? = nil,
        onReconnect: (@Sendable (String) -> Void)? = nil,
        onError: (@Sendable (String, String) -> Void)? = nil
    ) {
        self.devicePath = devicePath
        self.baudRate = baudRate
        self.guestAliases = guestAliases
        self.optional = optional
        self.onDisconnect = onDisconnect
        self.onReconnect = onReconnect
        self.onError = onError
    }
}

struct GuestSpecification: Sendable {
    let identifier: String
    let imageReference: String
    let imageDigest: String?
    let runsDirectory: URL
    let process: GuestProcessSpecification
    let resources: GuestResources
    let mounts: [GuestMountSpecification]
    let sockets: [GuestSocketSpecification]
    let serialPorts: [GuestSerialPortSpecification]
    let network: GuestNetworkSpecification

    init(identifier: String, imageReference: String, imageDigest: String? = nil,
         runsDirectory: URL, process: GuestProcessSpecification,
         resources: GuestResources, mounts: [GuestMountSpecification] = [],
         sockets: [GuestSocketSpecification] = [],
         serialPorts: [GuestSerialPortSpecification] = [],
         network: GuestNetworkSpecification) {
        self.identifier = identifier
        self.imageReference = imageReference
        self.imageDigest = imageDigest
        self.runsDirectory = runsDirectory
        self.process = process
        self.resources = resources
        self.mounts = mounts
        self.sockets = sockets
        self.serialPorts = serialPorts
        self.network = network
    }

    func validate() throws {
        let identifierBytes = identifier.utf8
        guard !identifierBytes.isEmpty, identifierBytes.count <= 128,
              identifier.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46
              }) else {
            throw GuestSpecificationError.invalidIdentifier
        }
        guard !imageReference.isEmpty, imageReference.utf8.count <= 1024,
              imageReference.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw GuestSpecificationError.invalidImage
        }
        if let imageDigest {
            guard imageDigest.hasPrefix("sha256:"), imageDigest.utf8.count == 71,
                  imageDigest.dropFirst(7).utf8.allSatisfy({
                      (48...57).contains($0) || (97...102).contains($0)
                  }) else {
                throw GuestSpecificationError.invalidImage
            }
        }
        guard process.arguments.allSatisfy({ !$0.utf8.contains(0) }),
              !process.hostname.isEmpty, process.hostname.utf8.count <= 128,
              process.environment.count <= 64,
              process.environment.allSatisfy({ key, value in
                  !key.isEmpty && key.utf8.count <= 128 &&
                  key.utf8.allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) ||
                          (97...122).contains($0) || $0 == 95
                  }) && value.utf8.count <= 4096 && !value.utf8.contains(0)
              }) else {
            throw GuestSpecificationError.invalidProcess
        }
        guard resources.cpus > 0, resources.cpus <= 64,
              resources.memoryBytes >= 128 * 1024 * 1024 else {
            throw GuestSpecificationError.invalidResources
        }
        for mount in mounts {
            let source: String
            let destination: String
            let format: String?
            switch mount {
            case .share(let mountSource, let mountDestination, _):
                source = mountSource
                destination = mountDestination
                format = nil
            case .block(let mountSource, let mountDestination, let mountFormat):
                source = mountSource
                destination = mountDestination
                format = mountFormat
            }
            guard !source.isEmpty, Self.validDestination(destination),
                  format.map({ $0 == "ext4" }) ?? true else {
                throw GuestSpecificationError.invalidMount(destination)
            }
        }
        let entries = mounts.map { mount -> (destination: String, isShare: Bool) in
            switch mount {
            case .share(_, let destination, _):
                (destination, true)
            case .block(_, let destination, _):
                (destination, false)
            }
        }
        for (index, entry) in entries.enumerated() {
            for later in entries.dropFirst(index + 1) {
                if later.destination == entry.destination {
                    throw GuestSpecificationError.invalidMount(entry.destination)
                }
                // Allow a child .share nested inside an earlier parent .share (e.g. /media + /media/EXTERNAL).
                if later.destination.hasPrefix(entry.destination + "/") {
                    guard entry.isShare && later.isShare else {
                        throw GuestSpecificationError.invalidMount(entry.destination)
                    }
                } else if entry.destination.hasPrefix(later.destination + "/") {
                    throw GuestSpecificationError.invalidMount(entry.destination)
                }
            }
        }
        var seenSerialPaths: Set<String> = []
        for port in serialPorts {
            guard SerialPortConfiguration.isValidDevicePath(port.devicePath),
                  SerialPortConfiguration.isValidBaudRate(port.baudRate),
                  seenSerialPaths.insert(port.devicePath).inserted else {
                throw GuestSpecificationError.invalidSerialPort(port.devicePath)
            }
            for alias in port.guestAliases {
                guard Self.validDestination(alias), alias != port.devicePath else {
                    throw GuestSpecificationError.invalidSerialPort(alias)
                }
            }
        }
        guard !network.identifierPrefix.isEmpty,
              network.identifierPrefix.utf8.count <= 64,
              network.identifierPrefix.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 95
              }) else {
            throw GuestSpecificationError.invalidNetwork
        }
    }

    private static func validDestination(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count <= 1024, !path.utf8.contains(0) else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return components.count > 1 &&
            components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
    }
}

protocol GuestRuntimeGuest: Sendable {
    func create() async throws
    func start() async throws
    func wait() async throws -> Int32
    func address() async throws -> String
    func stop(graceful: Bool) async throws
}

protocol ContainerGuestReference: GuestRuntimeGuest {
    func linuxContainer() async -> LinuxContainer?
}

protocol GuestRuntimeModule: Sendable {
    func prepare(_ specification: GuestSpecification) async throws -> any GuestRuntimeGuest
}
