import Containerization
import ContainerizationError
import ContainerizationExtras
import Darwin
import Foundation
import Network

struct SupervisorAppVMFactory: Sendable {
    let store: ImageStore
    let snapshots: SnapshotManager
    let kernel: Kernel
    let initfs: Mount
    let runs: URL
    let output: any Writer
    let errors: any Writer
    var appLogs: SupervisorAppLogs? = nil
    var sharedDirectory: URL? = nil
    var sharedFolderOrigins: (@Sendable () async -> SharedFolderOrigins)? = nil
    var activeSharedMounts: (@Sendable (SupervisorMount.Usage) async -> [SupervisorMountsEndpoint.ActiveSharedMount])? =
        nil
    var serialPortConfigurations: (@Sendable () async -> [SerialPortConfiguration])? = nil
    var serialPortRegistry: SerialPortRegistry? = nil
    var timezone: (@Sendable () async -> String)? = nil
    var coreVersion: (@Sendable () async -> String)? = nil
    let handler: SupervisorHTTPTransport.Handler
    let coreHandler: SupervisorHTTPTransport.Handler
    let coreSocket: URL?
    var authHandler: (@Sendable (SupervisorHTTPRequest, String) async -> SupervisorHTTPResponse)? = nil
    var servicesHandler: (@Sendable (SupervisorHTTPRequest, String) async -> SupervisorHTTPResponse)? = nil
    var discoveryHandler: (@Sendable (SupervisorHTTPRequest, String) async -> SupervisorHTTPResponse)? = nil
    let selfInfo: @Sendable (SupervisorAppRecord, SupervisorAPIVersion) async -> SupervisorHTTPResponse
    let selfOptions: @Sendable (SupervisorAppRecord) async -> SupervisorHTTPResponse
    let report: @Sendable (String) -> Void
    var onImagePullProgress: (@Sendable (Double) -> Void)? = nil

    private actor ImagePullProgressTracker {
        private let report: @Sendable (Double) -> Void
        private var downloaded: Int64 = 0
        private var total: Int64 = 0

        init(report: @escaping @Sendable (Double) -> Void) {
            self.report = report
        }

        func record(_ events: [ProgressEvent]) {
            for event in events {
                switch event {
                case .addSize(let value): downloaded += max(0, value)
                case .addTotalSize(let value): total += max(0, value)
                case .addItems, .addTotalItems: break
                }
            }
            let progress = total > 0 ? min(Double(downloaded) / Double(total), 1) : 0
            report(progress)
        }
    }

    func resolve(_ definition: SupervisorAppDefinition) async throws -> String {
        let image: Image
        if let build = definition.build {
            if !build.forceRebuild, let existing = try await store.getOrNil(reference: definition.image) {
                image = existing
            } else {
                image = try await SupervisorAppImageBuilder.build(definition, into: store)
            }
        } else if let existing = try await store.getOrNil(reference: definition.image) {
            image = existing
        } else if let onImagePullProgress {
            let tracker = ImagePullProgressTracker(report: onImagePullProgress)
            onImagePullProgress(0)
            image = try await store.pull(reference: definition.image, platform: .current) { events in
                await tracker.record(events)
            }
        } else {
            image = try await store.pull(reference: definition.image, platform: .current)
        }
        guard let config = try await image.config(for: .current).config,
            !LinuxProcessConfiguration(from: config).arguments.isEmpty
        else {
            throw RuntimeError.imageConfiguration
        }
        _ = try await snapshots.unpack(image)
        try Task.checkCancellation()
        return image.digest
    }

    static let realtimeDefaultRlimits: [SupervisorAppUlimit] = [
        SupervisorAppUlimit(name: "RLIMIT_RTPRIO", soft: 90, hard: 99),
        SupervisorAppUlimit(name: "RLIMIT_MEMLOCK", soft: 128 * 1024 * 1024, hard: 128 * 1024 * 1024),
    ]

    static func applyProcessLimitsAndCapabilities(
        to process: inout LinuxProcessConfiguration,
        for record: SupervisorAppRecord
    ) throws {
        if record.usesRealtime {
            if !process.capabilities.bounding.contains(.sysNice) {
                process.capabilities.bounding.append(.sysNice)
            }
            if !process.capabilities.effective.contains(.sysNice) {
                process.capabilities.effective.append(.sysNice)
            }
            if !process.capabilities.permitted.contains(.sysNice) {
                process.capabilities.permitted.append(.sysNice)
            }
        }
        var effectiveLimits: [SupervisorAppUlimit] = []
        if record.usesRealtime {
            let explicitNames = Set(record.ulimits.map(\.name))
            effectiveLimits.append(contentsOf: realtimeDefaultRlimits.filter { !explicitNames.contains($0.name) })
        }
        effectiveLimits.append(contentsOf: record.ulimits)
        if !effectiveLimits.isEmpty {
            process.rlimits = try effectiveLimits.map { limit in
                LinuxRLimit(kind: try LinuxRLimit.Kind(limit.name), hard: limit.hard, soft: limit.soft)
            }
        }
    }

    func launch(_ record: SupervisorAppRecord, data: URL) async throws -> any SupervisorAppGuest {
        let guest = SupervisorAppVM()
        do {
            try await guest.prepare(record, data: data, factory: self)
            try await guest.create()
            try await guest.start()
            return guest
        } catch {
            let original = error
            let cleanup = await Task.detached {
                do {
                    try await guest.stop(graceful: false)
                    return nil as String?
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let cleanup {
                throw SupervisorAppRuntimeError.cleanup("\(original.localizedDescription); \(cleanup)")
            }
            throw original
        }
    }
}

private struct SupervisorAppStdinStream: ReaderStream {
    private let asyncStream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init() {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.asyncStream = stream
        self.continuation = continuation
    }

    func stream() -> AsyncStream<Data> { asyncStream }

    func write(_ data: Data) {
        continuation.yield(data)
    }

    func finish() {
        continuation.finish()
    }
}

private actor SupervisorAppVM: SupervisorAppGuest {
    private static let guestSupervisorSocket = "/run/supervisor.sock"
    private var container: LinuxContainer?
    private var stdinStream: SupervisorAppStdinStream?
    private var network: VmnetNetwork?
    private var networkID: String?
    private var gateway: SupervisorAppGateway?
    private var reservation: SupervisorAppGateway?
    private var root: URL?
    private var socketDirectory: URL?
    private var guestAddress: String?
    private var forwarders: [PortForwarder] = []
    private var serialBridges: [SerialPortBridge] = []
    private var audioBridge: PulseAudioBridge?
    private var claimedSerialRegistry: SerialPortRegistry?
    private var claimedSerialSlug: String?
    private var forwardingFailure: String?
    private var report: (@Sendable (String) -> Void)?
    private var created = false
    private var started = false
    private var stopping = false
    private var startRecord: SupervisorAppRecord?
    private var startFactory: SupervisorAppVMFactory?
    private var startHost: String?
    private var startPort: Int?
    private var startToken: String?
    private var lastCPUSample: (usageUsec: UInt64, timestamp: ContinuousClock.Instant)?

    func prepare(_ record: SupervisorAppRecord, data: URL, factory: SupervisorAppVMFactory) async throws {
        report = factory.report
        let image: Image
        if let existing = try await factory.store.getOrNil(reference: record.image) {
            image = existing
        } else {
            image = try await factory.store.pull(reference: record.image, platform: .current)
        }
        guard image.digest == record.imageDigest else { throw RuntimeError.imageChanged }
        guard let imageConfig = try await image.config(for: .current).config else {
            throw RuntimeError.imageConfiguration
        }
        var process = LinuxProcessConfiguration(from: imageConfig)
        guard !process.arguments.isEmpty else { throw RuntimeError.imageConfiguration }
        _ = try await factory.snapshots.unpack(image)
        try Task.checkCancellation()
        let rootPath = factory.runs.appendingPathComponent("\(UUID().uuidString).ext4")
        root = rootPath
        let rootfs = try await factory.snapshots.clone(image, to: rootPath)
        try Task.checkCancellation()
        var guestNetwork = try VmnetNetwork()
        let id = "macha-app-\(UUID().uuidString.lowercased())"
        guard let interface = try guestNetwork.createInterface(id) else { throw RuntimeError.missingInterface }
        network = guestNetwork
        networkID = id
        let address = interface.ipv4Address.address.description
        guestAddress = address
        let host = guestNetwork.ipv4Gateway.description
        let token = try SupervisorAppGateway.makeToken()
        let authHandler: SupervisorHTTPTransport.Handler? =
            if let auth = factory.authHandler {
                { request in await auth(request, record.slug) }
            } else { nil }
        let servicesHandler: SupervisorHTTPTransport.Handler? =
            if let services = factory.servicesHandler {
                { request in await services(request, record.slug) }
            } else { nil }
        let discoveryHandler: SupervisorHTTPTransport.Handler? =
            if let discovery = factory.discoveryHandler {
                { request in await discovery(request, record.slug) }
            } else { nil }
        let reserved = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: address, token: token, slug: record.slug,
            supervisorAPI: record.supervisorAPI, supervisorRole: record.supervisorRole ?? .default,
            homeAssistantAPI: record.homeAssistantAPI, authAPI: record.usesAuthAPI,
            services: record.declaredServices,
            discovery: record.declaredDiscovery,
            coreSocket: factory.coreSocket,
            coreVersion: factory.coreVersion ?? { CoreVersion.minimumSupportedString },
            coreHandler: factory.coreHandler,
            authHandler: authHandler,
            servicesHandler: servicesHandler,
            discoveryHandler: discoveryHandler,
            selfInfoHandler: { request in
                let version: SupervisorAPIVersion = request.target.hasPrefix("/v2/") ? .v2 : .v1
                return await factory.selfInfo(record, version)
            },
            selfOptionsHandler: { _ in await factory.selfOptions(record) },
            handler: factory.handler
        )
        reservation = reserved
        guard let port = await reserved.port else { throw SupervisorHTTPTransportError.invalidAddress }
        let keys =
            ["SUPERVISOR", "SUPERVISOR_API", "SUPERVISOR_SOCKET", "SUPERVISOR_TOKEN", "HASSIO_TOKEN"]
            + (record.usesAudio ? ["PULSE_SERVER"] : [])
        let isFileEditor =
            record.slug == "core_configurator" && record.image.hasPrefix("ghcr.io/home-assistant/app-configurator:")
        let timezone = await factory.timezone?()
        let overridden =
            keys + Array(record.environment.keys)
            + (isFileEditor ? ["HC_ALLOWED_NETWORKS"] : [])
            + (timezone != nil && record.environment["TZ"] == nil ? ["TZ"] : [])
        process.environmentVariables.removeAll { item in overridden.contains { item.hasPrefix($0 + "=") } }
        if let timezone, record.environment["TZ"] == nil {
            process.environmentVariables.append("TZ=\(timezone)")
        }
        process.environmentVariables += record.environment.sorted { $0.key < $1.key }
            .filter { !isFileEditor || $0.key != "HC_ALLOWED_NETWORKS" }
            .map { "\($0.key)=\($0.value)" }
        let sockDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("macha-app-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sockDir, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        self.socketDirectory = sockDir
        process.environmentVariables += [
            "SUPERVISOR=\(host):\(port)", "SUPERVISOR_API=http://\(host):\(port)",
            "SUPERVISOR_SOCKET=\(Self.guestSupervisorSocket)",
            "SUPERVISOR_TOKEN=\(token)", "HASSIO_TOKEN=\(token)",
        ]
        if record.usesAudio {
            process.environmentVariables.append("PULSE_SERVER=unix:\(PulseAudioConfigFiles.guestSocketPath)")
        }
        if isFileEditor {
            process.environmentVariables.append("HC_ALLOWED_NETWORKS=127.0.0.1,\(host)")
        }
        if let appLogs = factory.appLogs {
            let log = try await appLogs.store(for: record.slug)
            process.stdout = log
            process.stderr = log
        } else {
            process.stdout = factory.output
            process.stderr = factory.errors
        }
        if record.stdin {
            let stream = SupervisorAppStdinStream()
            stdinStream = stream
            process.stdin = stream
        }
        try SupervisorAppVMFactory.applyProcessLimitsAndCapabilities(to: &process, for: record)
        var config = LinuxContainer.Configuration()
        config.process = process
        config.useInit = record.useInit
        config.hostname = record.slug.replacingOccurrences(of: "_", with: "-")
        config.interfaces = [interface]
        config.sockets.append(
            UnixSocketConfiguration(
                source: sockDir.appendingPathComponent("supervisor.sock"),
                destination: URL(fileURLWithPath: Self.guestSupervisorSocket),
                permissions: .init(rawValue: 0o600),
                direction: .into
            )
        )
        if record.usesAudio {
            let audioConfigDir = sockDir.appendingPathComponent("audio", isDirectory: true)
            try FileManager.default.createDirectory(
                at: audioConfigDir,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o755]
            )
            let pulseClientURL = audioConfigDir.appendingPathComponent("pulse-client.conf")
            let asoundURL = audioConfigDir.appendingPathComponent("asound.conf")
            try PulseAudioConfigFiles.pulseClientConf(
                defaultSink: record.audioOutput,
                defaultSource: record.audioInput
            ).write(to: pulseClientURL, atomically: true, encoding: .utf8)
            try PulseAudioConfigFiles.asoundConf().write(to: asoundURL, atomically: true, encoding: .utf8)
            config.mounts.append(
                .share(
                    source: pulseClientURL.path,
                    destination: PulseAudioConfigFiles.guestPulseClientConfPath,
                    options: ["ro"]
                ))
            config.mounts.append(
                .share(
                    source: asoundURL.path,
                    destination: PulseAudioConfigFiles.guestAsoundConfPath,
                    options: ["ro"]
                ))
            config.sockets.append(
                UnixSocketConfiguration(
                    source: sockDir.appendingPathComponent("pulse.sock"),
                    destination: URL(fileURLWithPath: PulseAudioConfigFiles.guestSocketPath),
                    permissions: .init(rawValue: 0o666),
                    direction: .into
                )
            )
        }
        let volume = try SupervisorAppData.volume(in: data)
        let mappings = record.mappings ?? []
        let dataDestination = mappings.first(where: { $0.folder == .data })?.destination ?? "/data"
        config.mounts.append(.block(format: "ext4", source: volume.path, destination: dataDestination, options: []))
        if record.tmpfs {
            config.mounts.append(
                .any(
                    type: "tmpfs", source: "tmpfs", destination: "/tmp",
                    options: ["mode=1777", "size=65536k"]))
        }
        if record.journald {
            if let sharedDirectory = factory.sharedDirectory {
                config.mounts.append(try SupervisorSharedFolders.journalMount(in: sharedDirectory))
            } else {
                config.mounts.append(
                    .any(
                        type: "tmpfs", source: "tmpfs", destination: "/var/log/journal",
                        options: ["ro", "size=1024k"]))
            }
        }
        let origins = await factory.sharedFolderOrigins?() ?? .default
        for mapping in mappings where mapping.folder != .data {
            guard let sharedDirectory = factory.sharedDirectory else {
                throw SupervisorAppRuntimeError.unavailable
            }
            config.mounts.append(
                try SupervisorSharedFolders.mount(
                    mapping, in: sharedDirectory, slug: record.slug, origins: origins
                ))
            let mountUsage: SupervisorMount.Usage? =
                switch mapping.folder {
                case .media: .media
                case .share: .share
                default: nil
                }
            if let mountUsage, let activeMounts = await factory.activeSharedMounts?(mountUsage), !activeMounts.isEmpty {
                let parentDirectory = try SupervisorSharedFolders.prepare(
                    mapping.folder, in: sharedDirectory, slug: record.slug, origins: origins
                )
                for sharedMount in activeMounts {
                    try SupervisorSharedFolders.prepareNestedMountpoint(name: sharedMount.name, in: parentDirectory)
                    let readOnly = mapping.readOnly || sharedMount.readOnly
                    let destination =
                        mapping.destination.hasSuffix("/")
                        ? "\(mapping.destination)\(sharedMount.name)"
                        : "\(mapping.destination)/\(sharedMount.name)"
                    config.mounts.append(
                        .share(
                            source: sharedMount.url.path,
                            destination: destination,
                            options: readOnly ? ["ro"] : []
                        ))
                }
            }
        }
        if let dns = interface.ipv4Gateway { config.dns = DNS(nameservers: [dns.description]) }
        if record.usesUART {
            let configured = await factory.serialPortConfigurations?() ?? []
            try await attachSerialPorts(configured: configured, record: record, factory: factory, config: &config)
        }
        let baseVMM = VZVirtualMachineManager(kernel: factory.kernel, initialFilesystem: factory.initfs)
        let vmm: any VirtualMachineManager =
            serialBridges.isEmpty
            ? baseVMM
            : SerialPortVirtualMachineManager(base: baseVMM, bridges: serialBridges)
        let container = try LinuxContainer(
            id, rootfs: rootfs, vmm: vmm,
            vm: VMResources(cpus: 2, memoryInBytes: 512 * 1024 * 1024 + VMResources.guestMemoryOverhead),
            configuration: config
        )
        self.container = container
        created = true
        try await container.create()
        try Task.checkCancellation()
        try await container.withVirtualMachineInstance { vm in
            guard let disk = vm.mounts[id]?.first(where: { $0.destination == dataDestination }) else {
                throw RuntimeError.startup("App data disk was not attached")
            }
            let agent = try await vm.dialAgent()
            do {
                guard let vminit = agent as? Vminitd else {
                    throw RuntimeError.startup("App data initialization requires the VM agent")
                }
                let mountpoint = "/run/macha-app-data"
                try await agent.mkdir(path: mountpoint, all: true, perms: 0o700)
                try await agent.mount(
                    .init(
                        type: disk.type, source: disk.source,
                        destination: mountpoint, options: []))
                do {
                    let options = try await vminit.stat(root: mountpoint, path: "options.json")
                    guard options.mode & UInt32(S_IFMT) == UInt32(S_IFREG) else {
                        throw RuntimeError.startup("App options path is not a regular file")
                    }
                } catch let error as ContainerizationError where error.code == .notFound {
                    // A missing options file is recreated below.
                }
                let port: UInt32 = 0x3000_0000
                let listener = try vm.listen(port)
                do {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            do {
                                try await vminit.copy(
                                    direction: .copyIn, root: mountpoint,
                                    path: "options.json", vsockPort: port, mode: 0o600)
                            } catch {
                                let original = error
                                do { try listener.finish() } catch {
                                    throw RuntimeError.cleanup(
                                        "\(original.localizedDescription); \(error.localizedDescription)")
                                }
                                throw original
                            }
                        }
                        group.addTask {
                            guard let connection = await listener.first(where: { _ in true }) else {
                                throw RuntimeError.startup("App options transfer was interrupted")
                            }
                            do {
                                let payload: Data
                                if let sharedDirectory = factory.sharedDirectory {
                                    let secrets = SupervisorAppOptions.loadSecrets(from: sharedDirectory)
                                    payload = try SupervisorAppOptions.resolveSecrets(in: record.options) {
                                        secrets[$0]
                                    }
                                } else {
                                    payload = record.options
                                }
                                try connection.write(contentsOf: payload)
                                try connection.close()
                            } catch {
                                let original = error
                                do { try connection.close() } catch {
                                    throw RuntimeError.cleanup(
                                        "\(original.localizedDescription); \(error.localizedDescription)")
                                }
                                throw original
                            }
                        }
                        try await group.waitForAll()
                    }
                    try listener.finish()
                } catch {
                    let original = error
                    do { try listener.finish() } catch {
                        throw RuntimeError.cleanup("\(original.localizedDescription); \(error.localizedDescription)")
                    }
                    throw original
                }
                try await agent.sync()
                try await agent.umount(path: mountpoint, flags: 0)
                try await agent.close()
            } catch {
                let original = error
                do { try await agent.close() } catch {
                    throw RuntimeError.cleanup("\(original.localizedDescription); \(error.localizedDescription)")
                }
                throw original
            }
        }
        startRecord = record
        startFactory = factory
        startHost = host
        startPort = port
        startToken = token
    }

    func create() async throws {
        guard !stopping else { throw SupervisorAppRuntimeError.busy }
        guard let container else { throw SupervisorAppRuntimeError.unavailable }
        if created { return }
        try await container.create()
        created = true
    }

    func start() async throws {
        guard !stopping else { throw SupervisorAppRuntimeError.busy }
        guard created, !started, let container else { throw SupervisorAppRuntimeError.notRunning }
        guard let record = startRecord, let factory = startFactory,
            let host = startHost, let port = startPort, let token = startToken,
            let address = guestAddress
        else {
            throw SupervisorAppRuntimeError.unavailable
        }
        do {
            let authHandler: SupervisorHTTPTransport.Handler? =
                if let auth = factory.authHandler {
                    { request in await auth(request, record.slug) }
                } else { nil }
            let servicesHandler: SupervisorHTTPTransport.Handler? =
                if let services = factory.servicesHandler {
                    { request in await services(request, record.slug) }
                } else { nil }
            let discoveryHandler: SupervisorHTTPTransport.Handler? =
                if let discovery = factory.discoveryHandler {
                    { request in await discovery(request, record.slug) }
                } else { nil }
            gateway = try await SupervisorAppGateway.start(
                host: host, port: port, guest: address, token: token, slug: record.slug,
                supervisorAPI: record.supervisorAPI, supervisorRole: record.supervisorRole ?? .default,
                homeAssistantAPI: record.homeAssistantAPI, authAPI: record.usesAuthAPI,
                services: record.declaredServices,
                discovery: record.declaredDiscovery,
                socketDirectory: socketDirectory,
                coreSocket: factory.coreSocket,
                coreVersion: factory.coreVersion ?? { CoreVersion.minimumSupportedString },
                coreHandler: factory.coreHandler,
                authHandler: authHandler,
                servicesHandler: servicesHandler,
                discoveryHandler: discoveryHandler,
                selfInfoHandler: { request in
                    let version: SupervisorAPIVersion = request.target.hasPrefix("/v2/") ? .v2 : .v1
                    return await factory.selfInfo(record, version)
                },
                selfOptionsHandler: { _ in await factory.selfOptions(record) },
                handler: factory.handler
            )
            if let reservation {
                try await reservation.stop()
                self.reservation = nil
            }
            if record.usesAudio, let socketDirectory {
                let bridge = PulseAudioBridge(
                    socketURL: socketDirectory.appendingPathComponent("pulse.sock"),
                    defaultSinkProfile: record.audioOutput,
                    defaultSourceProfile: record.audioInput
                )
                try bridge.start()
                self.audioBridge = bridge
            }
            try await container.start()
            started = true
            let addresses = record.ports.isEmpty ? [] : try localAddresses()
            for port in record.ports {
                guard let hostPort = NWEndpoint.Port(rawValue: port.host),
                    let guestPort = NWEndpoint.Port(rawValue: port.guest)
                else {
                    throw SupervisorAppRegistryError.invalidRecord
                }
                let forwarder = PortForwarder(addresses: addresses, port: hostPort, transport: port.transport)
                forwarders.append(forwarder)
                try await forwarder.start(guest: address, guestPort: guestPort) { [weak self] message in
                    Task { await self?.forwardingFailed(message) }
                }
                if let forwardingFailure { throw RuntimeError.startup(forwardingFailure) }
            }
            try Task.checkCancellation()
        } catch {
            let original = error
            do { try await stop(graceful: false) } catch {
                throw SupervisorAppRuntimeError.cleanup(
                    "\(original.localizedDescription); \(error.localizedDescription)"
                )
            }
            throw original
        }
    }

    func wait() async throws -> Int32 {
        guard let container, started else { throw SupervisorAppRuntimeError.notRunning }
        let result = try await container.wait().exitCode
        if let forwardingFailure { throw RuntimeError.startup(forwardingFailure) }
        return result
    }

    func address() throws -> String {
        guard started, let guestAddress else { throw SupervisorAppRuntimeError.notRunning }
        return guestAddress
    }

    func writeStdin(_ data: Data) throws {
        guard started, let stdinStream else { throw SupervisorAppRuntimeError.notRunning }
        stdinStream.write(data)
    }

    func stats() async throws -> SupervisorAppStats {
        guard let container, started else { return .zero }
        let raw = try await container.statistics(categories: .all)
        let now = ContinuousClock.now
        let cpuPercent: Double
        if let cpu = raw.cpu {
            if let previous = lastCPUSample, cpu.usageUsec >= previous.usageUsec {
                let elapsed = previous.timestamp.duration(to: now)
                let elapsedUsec =
                    Double(elapsed.components.seconds) * 1_000_000.0
                    + Double(elapsed.components.attoseconds) / 1_000_000_000_000.0
                if elapsedUsec > 0 {
                    let delta = Double(cpu.usageUsec - previous.usageUsec)
                    cpuPercent = ((delta / elapsedUsec) * 100.0 * 100.0).rounded() / 100.0
                } else {
                    cpuPercent = 0.0
                }
            } else {
                cpuPercent = 0.0
            }
            lastCPUSample = (cpu.usageUsec, now)
        } else {
            cpuPercent = 0.0
        }
        let memoryUsage = raw.memory?.usageBytes ?? 0
        let memoryLimit = raw.memory?.limitBytes ?? 0
        let memoryPercent: Double =
            memoryLimit > 0
            ? ((Double(memoryUsage) / Double(memoryLimit)) * 100.0 * 100.0).rounded() / 100.0
            : 0.0
        let nonLoopback = (raw.networks ?? []).filter { $0.interface != "lo" }
        let networkRx = nonLoopback.reduce(UInt64(0)) { $0 &+ $1.receivedBytes }
        let networkTx = nonLoopback.reduce(UInt64(0)) { $0 &+ $1.transmittedBytes }
        let devices = raw.blockIO?.devices ?? []
        let blkRead = devices.reduce(UInt64(0)) { $0 &+ $1.readBytes }
        let blkWrite = devices.reduce(UInt64(0)) { $0 &+ $1.writeBytes }
        return SupervisorAppStats(
            cpuPercent: cpuPercent,
            memoryUsage: memoryUsage,
            memoryLimit: memoryLimit,
            memoryPercent: memoryPercent,
            networkRx: networkRx,
            networkTx: networkTx,
            blkRead: blkRead,
            blkWrite: blkWrite
        )
    }

    func stop(graceful: Bool) async throws {
        guard !stopping else { throw SupervisorAppRuntimeError.busy }
        stopping = true
        defer { stopping = false }
        stdinStream?.finish()
        stdinStream = nil
        audioBridge?.stop()
        audioBridge = nil
        for bridge in serialBridges {
            bridge.close()
        }
        serialBridges.removeAll()
        if let registry = claimedSerialRegistry, let slug = claimedSerialSlug {
            await registry.releaseAll(for: slug)
            claimedSerialRegistry = nil
            claimedSerialSlug = nil
        }
        var failures: [String] = []
        if let reservation {
            do {
                try await reservation.stop()
                self.reservation = nil
            } catch { failures.append("API reservation: \(error.localizedDescription)") }
        }
        for forwarder in forwarders {
            do { try await forwarder.stop() } catch {
                failures.append("Port forwarding: \(error.localizedDescription)")
            }
        }
        if failures.isEmpty { forwarders.removeAll() }
        if let gateway {
            do {
                try await gateway.stop()
                self.gateway = nil
            } catch { failures.append("API listener: \(error.localizedDescription)") }
        }
        if let container, created {
            if started && graceful {
                do {
                    try await container.kill(.term)
                    _ = try await container.wait(timeoutInSeconds: 20)
                } catch { failures.append("Graceful shutdown: \(error.localizedDescription)") }
            }
            do {
                try await container.stop()
                self.container = nil
                created = false
                started = false
            } catch { failures.append("Guest: \(error.localizedDescription)") }
        }
        if container == nil, var network, let networkID {
            do {
                try network.releaseInterface(networkID)
                self.network = nil
                self.networkID = nil
                guestAddress = nil
            } catch { failures.append("Network: \(error.localizedDescription)") }
        }
        if container == nil, let root {
            do {
                if FileManager.default.fileExists(atPath: root.path) {
                    try FileManager.default.removeItem(at: root)
                }
                self.root = nil
            } catch { failures.append("Temporary filesystem: \(error.localizedDescription)") }
        }
        if container == nil, let socketDirectory {
            do {
                if FileManager.default.fileExists(atPath: socketDirectory.path) {
                    try FileManager.default.removeItem(at: socketDirectory)
                }
                self.socketDirectory = nil
            } catch { failures.append("API socket directory: \(error.localizedDescription)") }
        }
        if !failures.isEmpty { throw SupervisorAppRuntimeError.cleanup(failures.joined(separator: "; ")) }
    }

    private func forwardingFailed(_ message: String) async {
        guard started, !stopping, forwardingFailure == nil else { return }
        forwardingFailure = message
        report?("App port forwarding failed: \(message)")
        guard let container else { return }
        do {
            try await container.kill(.kill)
        } catch {
            report?("App could not be stopped after port forwarding failed: \(error.localizedDescription)")
            do { try await container.stop() } catch {
                report?("App VM cleanup also failed: \(error.localizedDescription)")
            }
        }
    }

    private func attachSerialPorts(
        configured: [SerialPortConfiguration],
        record: SupervisorAppRecord,
        factory: SupervisorAppVMFactory,
        config: inout LinuxContainer.Configuration
    ) async throws {
        guard !configured.isEmpty else { return }
        let hostDevices = HostUSBSerialDevices.discover()
        let hostDeviceInfoByPath = Dictionary(
            uniqueKeysWithValues: hostDevices.map { ($0.devicePath, $0) }
        )
        let byPath = Dictionary(uniqueKeysWithValues: configured.map { ($0.devicePath, $0) })
        let requested = SerialPortDeviceSelection.resolveRequestedDevicePaths(
            from: record.options,
            hostDevices: hostDevices
        )
        let requestedConfigured = requested.compactMap { byPath[$0] }

        let candidates: [SerialPortConfiguration]
        let failOnUnavailable: Bool
        if !requestedConfigured.isEmpty {
            if let registry = factory.serialPortRegistry {
                try await registry.claim(requestedConfigured.map(\.devicePath), for: record.slug)
                claimedSerialRegistry = registry
                claimedSerialSlug = record.slug
            }
            candidates = requestedConfigured
            failOnUnavailable = true
        } else {
            if let registry = factory.serialPortRegistry {
                let (claimed, skipped) = await registry.claimAvailable(configured.map(\.devicePath), for: record.slug)
                for item in skipped {
                    factory.report(
                        "App \(record.slug) skipping serial device \(item.path): already in use by \(item.owner).")
                }
                if !claimed.isEmpty {
                    claimedSerialRegistry = registry
                    claimedSerialSlug = record.slug
                }
                candidates = claimed.compactMap { byPath[$0] }
            } else {
                candidates = configured
            }
            failOnUnavailable = false
        }

        for item in candidates {
            do {
                let bridge = try SerialPortBridge(
                    devicePath: item.devicePath,
                    baudRate: item.baudRate,
                    onDisconnect: { path, reason in
                        factory.report("App \(record.slug) serial device \(path) disconnected: \(reason)")
                    },
                    onReconnect: { path in
                        factory.report("App \(record.slug) serial device \(path) reconnected.")
                    }
                )
                serialBridges.append(bridge)
                let guestDevice = "/dev/hvc\(serialBridges.count)"
                config.mounts.append(
                    .any(
                        type: "none",
                        source: guestDevice,
                        destination: item.devicePath,
                        options: ["bind"]
                    ))
                if let byID = hostDeviceInfoByPath[item.devicePath]?.byID {
                    config.mounts.append(
                        .any(
                            type: "none",
                            source: guestDevice,
                            destination: byID,
                            options: ["bind"]
                        ))
                }
            } catch {
                if let registry = factory.serialPortRegistry {
                    await registry.release([item.devicePath], for: record.slug)
                }
                if failOnUnavailable {
                    throw error
                }
                factory.report(
                    "App \(record.slug) could not open serial device \(item.devicePath): \(error.localizedDescription)")
            }
        }
    }
}
