import Containerization
import ContainerizationExtras
import Darwin
import Foundation
import Virtualization

enum ContainerGuestRuntimeError: LocalizedError, Equatable {
    case imageChanged
    case imageConfiguration
    case missingInterface
    case alreadyCreated
    case notCreated
    case alreadyStarted
    case notStarted
    case busy
    case cleanup(String)

    var errorDescription: String? {
        switch self {
        case .imageChanged: "The guest image changed during preparation."
        case .imageConfiguration: "The guest image has no valid process configuration."
        case .missingInterface: "The guest network interface could not be created."
        case .alreadyCreated: "The guest container has already been created."
        case .notCreated: "The guest container has not been created."
        case .alreadyStarted: "The guest container is already running."
        case .notStarted: "The guest container is not running."
        case .busy: "The guest container is already changing state."
        case .cleanup(let message): "Guest cleanup failed: \(message)"
        }
    }
}

private final class GuestClosureWriter: Writer, @unchecked Sendable {
    private let writeData: @Sendable (Data) throws -> Void

    init(_ writeData: @escaping @Sendable (Data) throws -> Void) {
        self.writeData = writeData
    }

    func write(_ data: Data) throws {
        try writeData(data)
    }

    func close() throws {}
}

final class IsolatedGuestInterface: Interface, VZInterface, @unchecked Sendable {
    let ipv4Address: CIDRv4
    let ipv4Gateway: IPv4Address? = nil
    let macAddress: MACAddress? = nil

    private let guestSocket: FileHandle
    private let peerSocket: FileHandle
    private let reader: DispatchSourceRead

    init(address: CIDRv4) throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &descriptors) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let flags = fcntl(descriptors[1], F_GETFL)
        guard flags >= 0, fcntl(descriptors[1], F_SETFL, flags | O_NONBLOCK) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(descriptors[0])
            close(descriptors[1])
            throw error
        }
        ipv4Address = address
        guestSocket = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        peerSocket = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        reader = DispatchSource.makeReadSource(
            fileDescriptor: descriptors[1],
            queue: DispatchQueue(label: "macha.isolated-network"))
        let peer = peerSocket
        reader.setEventHandler { [weak self] in self?.discardPackets() }
        reader.setCancelHandler {
            do { try peer.close() } catch {
                UnifiedLogging.supervisor.error(
                    "isolated network socket cleanup failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        reader.resume()
    }

    deinit { reader.cancel() }

    func device() throws -> VZVirtioNetworkDeviceConfiguration {
        let configuration = VZVirtioNetworkDeviceConfiguration()
        configuration.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: guestSocket)
        return configuration
    }

    private func discardPackets() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = recv(peerSocket.fileDescriptor, &buffer, buffer.count, 0)
            if count >= 0 { continue }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            UnifiedLogging.supervisor.error("isolated network packet discard failed: \(errno, privacy: .public)")
            reader.cancel()
            return
        }
    }
}

struct ContainerGuestRuntime: GuestRuntimeModule {
    let store: ImageStore
    let snapshots: SnapshotManager
    let kernel: Kernel
    let initfs: Mount

    func prepare(_ specification: GuestSpecification) async throws -> any GuestRuntimeGuest {
        try specification.validate()

        let image: Image
        if let existing = try await store.getOrNil(reference: specification.imageReference) {
            image = existing
        } else {
            image = try await store.pull(reference: specification.imageReference, platform: .current)
        }
        if let digest = specification.imageDigest, image.digest != digest {
            throw ContainerGuestRuntimeError.imageChanged
        }
        guard let imageConfig = try await image.config(for: .current).config else {
            throw ContainerGuestRuntimeError.imageConfiguration
        }
        var process = LinuxProcessConfiguration(from: imageConfig)
        if !specification.process.arguments.isEmpty {
            process.arguments = specification.process.arguments
        }
        guard !process.arguments.isEmpty else {
            throw ContainerGuestRuntimeError.imageConfiguration
        }
        let overrideKeys = Set(specification.process.environment.keys)
        process.environmentVariables.removeAll { item in
            overrideKeys.contains { key in item.hasPrefix("\(key)=") }
        }
        process.environmentVariables += specification.process.environment.sorted {
            $0.key < $1.key
        }.map { "\($0.key)=\($0.value)" }
        process.stdout = writer(for: specification.process.stdout)
        process.stderr = writer(for: specification.process.stderr)

        _ = try await snapshots.unpack(image)
        try Task.checkCancellation()

        let rootPath = specification.runsDirectory.appendingPathComponent(
            "\(UUID().uuidString).ext4"
        )
        let rootfs = try await snapshots.clone(image, to: rootPath)

        var guestNetwork: VmnetNetwork?
        var networkID: String?
        var serialBridges: [SerialPortBridge] = []
        do {
            try Task.checkCancellation()
            var network = try VmnetNetwork()
            let id = "\(specification.network.identifierPrefix)-\(UUID().uuidString.lowercased())"
            guard let interface = try network.createInterface(id) else {
                throw ContainerGuestRuntimeError.missingInterface
            }
            guestNetwork = network
            networkID = id
            let networkValue = network
            let networkIDValue = id
            let address = interface.ipv4Address.address.description
            if let gatewayKey = specification.network.gatewayEnvironmentKey,
                let gateway = interface.ipv4Gateway
            {
                process.environmentVariables.removeAll { $0.hasPrefix("\(gatewayKey)=") }
                process.environmentVariables.append("\(gatewayKey)=\(gateway.description)")
            }
            var configuration = LinuxContainer.Configuration()
            configuration.process = process
            configuration.useInit = specification.process.useInit
            configuration.hostname = specification.process.hostname
            if specification.process.dropNetAdmin {
                configuration.process.capabilities.bounding.removeAll { $0 == .netAdmin }
                configuration.process.capabilities.effective.removeAll { $0 == .netAdmin }
                configuration.process.capabilities.permitted.removeAll { $0 == .netAdmin }
                configuration.process.capabilities.inheritable.removeAll { $0 == .netAdmin }
                configuration.process.capabilities.ambient.removeAll { $0 == .netAdmin }
            }
            configuration.cpus = Int(specification.resources.cpus)
            configuration.memoryInBytes = specification.resources.memoryBytes
            if specification.network.isolated {
                configuration.interfaces = [try IsolatedGuestInterface(address: interface.ipv4Address)]
            } else {
                configuration.interfaces = [interface]
            }
            if !specification.network.isolated, specification.network.dnsEnabled, let gateway = interface.ipv4Gateway {
                configuration.dns = DNS(nameservers: [gateway.description])
            }
            for mount in specification.mounts {
                switch mount {
                case .share(let source, let destination, let readOnly):
                    configuration.mounts.append(
                        .share(
                            source: source,
                            destination: destination,
                            options: readOnly ? ["ro"] : []
                        ))
                case .block(let source, let destination, let format):
                    configuration.mounts.append(.block(format: format, source: source, destination: destination))
                }
            }
            for socket in specification.sockets {
                let direction: UnixSocketConfiguration.Direction
                switch socket.direction {
                case .into:
                    direction = .into
                case .outOf:
                    direction = .outOf
                }
                configuration.sockets.append(
                    UnixSocketConfiguration(
                        source: socket.source,
                        destination: socket.destination,
                        permissions: .init(rawValue: socket.mode),
                        direction: direction
                    )
                )
            }

            for port in specification.serialPorts {
                do {
                    let bridge = try SerialPortBridge(
                        devicePath: port.devicePath,
                        baudRate: port.baudRate,
                        onDisconnect: port.onDisconnect,
                        onReconnect: port.onReconnect
                    )
                    serialBridges.append(bridge)
                    let guestDevice = "/dev/hvc\(serialBridges.count)"
                    configuration.mounts.append(
                        .any(
                            type: "none",
                            source: guestDevice,
                            destination: port.devicePath,
                            options: ["bind"]
                        ))
                    for alias in port.guestAliases {
                        configuration.mounts.append(
                            .any(
                                type: "none",
                                source: guestDevice,
                                destination: alias,
                                options: ["bind"]
                            ))
                    }
                } catch {
                    if port.optional {
                        port.onError?(port.devicePath, error.localizedDescription)
                        continue
                    }
                    throw error
                }
            }

            let baseVMM = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfs)
            let vmm: any VirtualMachineManager =
                serialBridges.isEmpty
                ? baseVMM
                : SerialPortVirtualMachineManager(base: baseVMM, bridges: serialBridges)
            let container = try LinuxContainer(
                networkIDValue,
                rootfs: rootfs,
                vmm: vmm,
                vm: VMResources(
                    cpus: Int(specification.resources.cpus),
                    memoryInBytes: specification.resources.memoryBytes + VMResources.guestMemoryOverhead
                ),
                configuration: configuration
            )
            return ContainerGuest(
                container: container,
                network: networkValue,
                networkID: networkIDValue,
                root: rootPath,
                address: address,
                serialBridges: serialBridges
            )
        } catch {
            for bridge in serialBridges {
                bridge.close()
            }
            var failures: [String] = []
            if var network = guestNetwork, let id = networkID {
                do { try network.releaseInterface(id) } catch {
                    failures.append("Network: \(error.localizedDescription)")
                }
            }
            do {
                if FileManager.default.fileExists(atPath: rootPath.path) {
                    try FileManager.default.removeItem(at: rootPath)
                }
            } catch {
                failures.append("Temporary filesystem: \(error.localizedDescription)")
            }
            if failures.isEmpty {
                throw error
            }
            throw ContainerGuestRuntimeError.cleanup(
                "\(error.localizedDescription); \(failures.joined(separator: "; "))"
            )
        }
    }

    private func writer(for output: GuestOutput) -> (any Writer)? {
        switch output {
        case .discard:
            nil
        case .writer(let write):
            GuestClosureWriter(write)
        }
    }
}

actor ContainerGuest: ContainerGuestReference {
    private let container: LinuxContainer
    private var network: VmnetNetwork
    private let networkID: String
    private let root: URL
    private let addressValue: String
    private let gatewayValue: String
    private let subnetValue: String
    private var serialBridges: [SerialPortBridge]
    private var created = false
    private var started = false
    private var stopping = false
    private var stopped = false

    init(
        container: LinuxContainer, network: VmnetNetwork, networkID: String,
        root: URL, address: String, serialBridges: [SerialPortBridge] = []
    ) {
        self.container = container
        self.network = network
        self.networkID = networkID
        self.root = root
        addressValue = address
        gatewayValue = network.ipv4Gateway.description
        subnetValue = String(describing: network.subnet)
        self.serialBridges = serialBridges
    }

    func linuxContainer() async -> LinuxContainer? {
        container
    }

    func gatewayAddress() async -> String {
        gatewayValue
    }

    func subnetDescription() async -> String {
        subnetValue
    }

    func create() async throws {
        guard !stopping else { throw ContainerGuestRuntimeError.busy }
        guard !created else { throw ContainerGuestRuntimeError.alreadyCreated }
        do {
            try await container.create()
            created = true
        } catch {
            try await cleanupAfterFailure(error)
            throw error
        }
    }

    func start() async throws {
        guard !stopping else { throw ContainerGuestRuntimeError.busy }
        guard created else { throw ContainerGuestRuntimeError.notCreated }
        guard !started else { throw ContainerGuestRuntimeError.alreadyStarted }
        do {
            try await container.start()
            started = true
        } catch {
            try await cleanupAfterFailure(error)
            throw error
        }
    }

    func wait() async throws -> Int32 {
        guard started else { throw ContainerGuestRuntimeError.notStarted }
        let status = try await container.wait()
        return status.exitCode
    }

    func address() async throws -> String {
        guard started else { throw ContainerGuestRuntimeError.notStarted }
        return addressValue
    }

    func stop(graceful: Bool) async throws {
        guard !stopping else { throw ContainerGuestRuntimeError.busy }
        stopping = true
        defer { stopping = false }
        guard !stopped else { return }

        for bridge in serialBridges {
            bridge.close()
        }
        serialBridges.removeAll()

        var failures: [String] = []
        if created, started, graceful {
            do {
                try await container.kill(.term)
                _ = try await container.wait(timeoutInSeconds: 20)
            } catch {
                failures.append("Graceful shutdown: \(error.localizedDescription)")
            }
        }
        if created {
            do {
                try await container.stop()
            } catch {
                failures.append("Guest: \(error.localizedDescription)")
                throw ContainerGuestRuntimeError.cleanup(failures.joined(separator: "; "))
            }
            created = false
            started = false
        }
        do {
            try network.releaseInterface(networkID)
        } catch {
            failures.append("Network: \(error.localizedDescription)")
        }
        do {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        } catch {
            failures.append("Temporary filesystem: \(error.localizedDescription)")
        }
        stopped = failures.isEmpty
        if !failures.isEmpty {
            throw ContainerGuestRuntimeError.cleanup(failures.joined(separator: "; "))
        }
    }

    private func cleanupAfterFailure(_ original: Error) async throws {
        for bridge in serialBridges {
            bridge.close()
        }
        serialBridges.removeAll()
        var failures: [String] = []
        do { try await container.stop() } catch {
            throw ContainerGuestRuntimeError.cleanup(
                "\(original.localizedDescription); Guest: \(error.localizedDescription)"
            )
        }
        created = false
        started = false
        do { try network.releaseInterface(networkID) } catch {
            failures.append("Network: \(error.localizedDescription)")
        }
        do {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        } catch {
            failures.append("Temporary filesystem: \(error.localizedDescription)")
        }
        stopped = failures.isEmpty
        if !failures.isEmpty {
            throw ContainerGuestRuntimeError.cleanup(
                "\(original.localizedDescription); \(failures.joined(separator: "; "))"
            )
        }
    }
}
