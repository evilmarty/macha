import Containerization
import ContainerizationExtras
import Darwin
import Foundation
import Network

public enum RuntimeEvent: Sendable {
    case progress(String)
    case endpoints([String])
    case failed(String)
    case discoveryWarning(String)
}

public protocol SupervisorRuntime: Sendable {
    func start(report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String]
    func stop() async throws
}

public enum SupervisorLifecycleError: LocalizedError {
    case busy
    case recoveryRequired

    public var errorDescription: String? {
        switch self {
        case .busy: "A backup or restore is running. Wait for it to finish and try again."
        case .recoveryRequired: "An interrupted backup or restore requires recovery before Core can be controlled."
        }
    }
}

enum RuntimeError: LocalizedError {
    case alreadyRunning
    case anotherInstance
    case imageChanged
    case imageConfiguration
    case missingInterface
    case exitedDuringStartup
    case readinessTimedOut(String)
    case startup(String)
    case cleanup(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning: "Core is already running or starting."
        case .anotherInstance: "Another macha process is using this data directory."
        case .imageChanged: "The stored Core image no longer matches the installed image identity."
        case .imageConfiguration: "The Core image does not contain a process configuration."
        case .missingInterface: "The guest network interface could not be created."
        case .exitedDuringStartup: "Core exited while starting. Open Logs for details."
        case .readinessTimedOut(let detail): "Core did not respond within three minutes: \(detail) Open Logs for details."
        case .startup(let message): message
        case .cleanup(let message): message
        }
    }
}

private struct InstalledImage: Codable {
    let reference: String
    let digest: String
}

private final class LocalRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url, let destination = request.url,
              destination.scheme == original.scheme, destination.host == original.host,
              destination.port == original.port else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private struct ActiveInstance {
    let id: String
    let rootfs: URL
    let container: LinuxContainer
    var network: VmnetNetwork
    var forwarder: PortForwarder?
    var discoveryRelay: MDNSRelay?
    var created = false
    var started = false
}

public actor MachaRuntime: SupervisorRuntime {
    public static let imageReference = "ghcr.io/home-assistant/home-assistant:stable"
    private let directory: URL
    private let lockFD: Int32
    private let session: URLSession
    public nonisolated let logs: LogStore
    public nonisolated let supervisorLog: SupervisorLog
    private var active: ActiveInstance?
    private var watcher: Task<Void, Never>?
    private var portWatcher: Task<Void, Never>?
    private var launchID: UUID?
    private var cleanupTask: Task<Void, Error>?
    private var cleanupFailure: String?
    private var reportEvent: (@Sendable (RuntimeEvent) -> Void)?
    private var isStarting = false
    private var startupFailure: String?
    private var startupExited = false

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("macha.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw RuntimeError.anotherInstance
        }
        do {
            logs = try LogStore(directory: directory.appendingPathComponent("logs"),
                                coreLog: directory.appendingPathComponent("config/home-assistant.log"))
            supervisorLog = try SupervisorLog(directory: directory.appendingPathComponent("logs"))
            lockFD = fd
            let settings = URLSessionConfiguration.ephemeral
            settings.timeoutIntervalForRequest = 2
            settings.connectionProxyDictionary = [:]
            settings.urlCache = nil
            settings.requestCachePolicy = .reloadIgnoringLocalCacheData
            session = URLSession(configuration: settings, delegate: LocalRedirectPolicy(), delegateQueue: nil)
        } catch {
            close(fd)
            throw error
        }
    }

    deinit {
        session.invalidateAndCancel()
        close(lockFD)
    }

    public func start(report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String] {
        try await start(report: report, completingRestore: nil)
    }

    // The restore coordinator calls this only after the restore guest has
    // stopped and the candidate has been committed.
    func startRestoredCore(job: SupervisorJob, report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String] {
        try await start(report: report, completingRestore: job)
    }

    private func start(
        report: @escaping @Sendable (RuntimeEvent) -> Void, completingRestore job: SupervisorJob?
    ) async throws -> [String] {
        if let cleanupFailure { throw RuntimeError.cleanup(cleanupFailure) }
        guard active == nil, launchID == nil, cleanupTask == nil else { throw RuntimeError.alreadyRunning }
        let generation = UUID()
        launchID = generation
        reportEvent = report
        isStarting = true
        startupFailure = nil
        startupExited = false
        defer { isStarting = false }
        do {
            try SupervisorRestoreJournal.requireClearForStartup(directory: directory, completingRestore: job)
            let configDir = directory.appendingPathComponent("config")
            let runs = directory.appendingPathComponent("runs")
            for path in [configDir, runs] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            try removeStaleRoots(in: runs)
            let store = try ImageStore(path: directory.appendingPathComponent("images"))

            report(.progress("Preparing the Linux kernel"))
            let kernel = try await GuestArtifacts.kernel(in: directory)
            try Task.checkCancellation()
            report(.progress("Preparing the guest runtime"))
            let initfs = try await GuestArtifacts.initFilesystem(store: store, directory: directory)
            try Task.checkCancellation()
            report(.progress("Preparing Home Assistant Core"))
            let image = try await installedImage(store: store)
            guard let imageConfig = try await image.config(for: .current).config else {
                throw RuntimeError.imageConfiguration
            }
            let snapshots = try SnapshotManager(path: directory.appendingPathComponent("snapshots"),
                                                capacityInBytes: 16 * 1024 * 1024 * 1024)
            _ = try await snapshots.unpack(image)
            try Task.checkCancellation()
            let rootPath = runs.appendingPathComponent("\(generation.uuidString).ext4")
            let rootfs = try await snapshots.clone(image, to: rootPath)
            try Task.checkCancellation()
            let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfs)
            var network = try VmnetNetwork()
            let id = "macha-\(generation.uuidString.lowercased())"
            guard let interface = try network.createInterface(id) else { throw RuntimeError.missingInterface }
            let guest = interface.ipv4Address.address.description
            let vmGateway = network.ipv4Gateway.description
            let addresses = try localAddresses()
            var config = LinuxContainer.Configuration()
            config.process = LinuxProcessConfiguration(from: imageConfig)
            config.process.environmentVariables = Self.restoreEnvironment(
                config.process.environmentVariables, job: job
            )
            config.process.stdout = logs
            config.process.stderr = logs
            config.interfaces = [interface]
            config.mounts.append(.share(source: configDir.path, destination: "/config"))
            if let gateway = interface.ipv4Gateway {
                config.dns = DNS(nameservers: [gateway.description])
            }
            let container = try LinuxContainer(id, rootfs: rootfs, vmm: vmm,
                vm: VMResources(cpus: 4, memoryInBytes: 1024 * 1024 * 1024 + VMResources.guestMemoryOverhead),
                configuration: config)
            active = ActiveInstance(id: id, rootfs: rootPath, container: container,
                                    network: network)
            report(.progress("Starting Core"))
            try await container.create()
            active?.created = true
            try checkStartup(generation)
            do {
                let relay = try MDNSRelay(gateway: vmGateway, guest: guest) { [weak self] message in
                    Task { await self?.discoveryRelayFailed(generation, message: message) }
                }
                active?.discoveryRelay = relay
            } catch {
                report(.discoveryWarning("Network discovery is unavailable: \(error.localizedDescription)"))
            }
            try await container.start()
            active?.started = true
            try checkStartup(generation)
            watcher = Task { [weak self] in
                do {
                    let status = try await container.wait()
                    guard !Task.isCancelled else { return }
                    await self?.unexpectedExit(generation, message: "Core exited with status \(status.exitCode).")
                } catch {
                    guard !Task.isCancelled else { return }
                    await self?.unexpectedExit(generation, message: "Core monitoring failed: \(error.localizedDescription)")
                }
            }

            report(.progress("Waiting for Core to respond"))
            let port = try await waitForActivePort(guest: guest, generation: generation)
            let endpoints = try await endpointSelection(addresses: addresses, vmGateway: vmGateway,
                                                        port: port, generation: generation)
            try await startForwarder(port: port, guest: guest, addresses: endpoints.listenerAddresses,
                                     generation: generation)
            try await waitForHTTP(port: port, generation: generation)
            try checkStartup(generation)
            portWatcher = Task { [weak self] in
                await self?.monitorPort(port, guest: guest, addresses: addresses,
                                        vmGateway: vmGateway, generation: generation)
            }
            return endpoints.urls
        } catch {
            let original = error
            let cancelled = Task.isCancelled || original is CancellationError
            do {
                try await stop(graceful: !startupExited)
            } catch {
                throw RuntimeError.cleanup("\(original.localizedDescription) Cleanup also failed: \(error.localizedDescription)")
            }
            if cancelled { throw CancellationError() }
            throw original
        }
    }

    public func stop() async throws {
        try await stop(graceful: true)
    }

    static func restoreEnvironment(_ environment: [String], job: SupervisorJob?) -> [String] {
        guard let job else { return environment }
        let id = job.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return environment.filter { !$0.hasPrefix("SUPERVISOR_RESTORE_JOB_ID=") }
            + ["SUPERVISOR_RESTORE_JOB_ID=\(id)"]
    }

    private func stop(graceful: Bool) async throws {
        if let cleanupTask {
            try await cleanupTask.value
            return
        }
        if let cleanupFailure { throw RuntimeError.cleanup(cleanupFailure) }
        launchID = nil
        reportEvent = nil
        watcher?.cancel()
        watcher = nil
        portWatcher?.cancel()
        portWatcher = nil
        guard let instance = active else { return }
        active = nil
        let task = Task { try await Self.cleanup(instance, graceful: graceful) }
        cleanupTask = task
        do {
            try await task.value
            cleanupTask = nil
        } catch {
            cleanupTask = nil
            cleanupFailure = error.localizedDescription
            throw error
        }
    }

    private static func cleanup(_ original: ActiveInstance, graceful: Bool) async throws {
        var instance = original
        var failures: [String] = []
        do { try await instance.forwarder?.stop() }
        catch { failures.append("Forwarder cleanup failed: \(error.localizedDescription)") }
        await instance.discoveryRelay?.stop()
        if instance.created {
            if instance.started && graceful {
                do {
                    try await instance.container.kill(.term)
                    _ = try await instance.container.wait(timeoutInSeconds: 20)
                } catch {
                    failures.append("Graceful Core shutdown failed: \(error.localizedDescription)")
                }
            }
            do {
                try await instance.container.stop()
            } catch {
                failures.append("VM cleanup failed: \(error.localizedDescription)")
            }
        }
        do { try instance.network.releaseInterface(instance.id) }
        catch { failures.append("Network cleanup failed: \(error.localizedDescription)") }
        if failures.isEmpty {
            do { try FileManager.default.removeItem(at: instance.rootfs) }
            catch { failures.append("Temporary filesystem cleanup failed: \(error.localizedDescription)") }
        }
        if !failures.isEmpty { throw RuntimeError.cleanup(failures.joined(separator: " ")) }
    }

    private func installedImage(store: ImageStore) async throws -> Image {
        let record = directory.appendingPathComponent("installed-image.json")
        if FileManager.default.fileExists(atPath: record.path) {
            let installed = try JSONDecoder().decode(InstalledImage.self, from: Data(contentsOf: record))
            let image = try await store.get(reference: installed.reference)
            guard installed.reference == Self.imageReference, image.digest == installed.digest else {
                throw RuntimeError.imageChanged
            }
            return image
        }
        let image = try await store.pull(reference: Self.imageReference, platform: .current)
        let installed = InstalledImage(reference: Self.imageReference, digest: image.digest)
        try JSONEncoder().encode(installed).write(to: record, options: .atomic)
        return image
    }

    private func configuredPorts() throws -> [UInt16]? {
        let file = directory.appendingPathComponent("config/.storage/http")
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        return try CoreHTTPPorts.candidates(from: data)
    }

    private func activePort(guest: String) async throws -> UInt16? {
        guard let candidates = try configuredPorts() else { return nil }
        let session = self.session
        let port = try await CoreHTTPPorts.activePort(in: candidates) { candidate in
            let url = URL(string: "http://\(guest):\(candidate)/")!
            do {
                let (body, response) = try await session.data(from: url)
                return (response as? HTTPURLResponse)?.statusCode == 200
                    && String(decoding: body, as: UTF8.self).contains("Home Assistant")
            } catch let error as URLError {
                switch error.code {
                case .cancelled:
                    throw CancellationError()
                case .timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
                    return false
                default:
                    throw error
                }
            }
        }
        if port == nil {
            try await CoreHTTPPorts.checkLocalAccess(to: guest, port: candidates[0])
        }
        return port
    }

    private func waitForActivePort(guest: String, generation: UUID) async throws -> UInt16 {
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        while ContinuousClock.now < deadline {
            try checkStartup(generation)
            if let port = try await activePort(guest: guest) { return port }
            try await Task.sleep(for: .seconds(2))
        }
        throw RuntimeError.readinessTimedOut("The active Home Assistant HTTP port could not be determined.")
    }

    private func startForwarder(port: UInt16, guest: String, addresses: [String], generation: UUID) async throws {
        try checkStartup(generation)
        let forwarder = PortForwarder(addresses: addresses, port: NWEndpoint.Port(rawValue: port)!)
        active?.forwarder = forwarder
        try await forwarder.start(guest: guest) { [weak self] message in
            Task { await self?.forwarderFailed(generation, message: message) }
        }
        try checkStartup(generation)
    }

    private func endpointSelection(addresses: [String], vmGateway: String, port: UInt16,
                                   generation: UUID) async throws -> CoreEndpoints.Selection {
        let available = try localAddresses(including: vmGateway)
        let gateway = available.contains(vmGateway) ? vmGateway : nil
        let result = await Task.detached {
            CoreEndpoints.current(addresses: addresses, vmGateway: gateway, port: port)
        }.value
        try checkStartup(generation)
        return result
    }

    private func monitorPort(_ initialPort: UInt16, guest: String, addresses: [String],
                             vmGateway: String, generation: UUID) async {
        var current = initialPort
        do {
            while true {
                try await Task.sleep(for: .seconds(5))
                try checkStartup(generation)
                let found = try await activePort(guest: guest)
                try checkStartup(generation)
                if found == current { continue }
                try await active?.forwarder?.stop()
                try checkStartup(generation)
                active?.forwarder = nil
                reportEvent?(.progress("Waiting for Core to respond"))
                let port: UInt16
                if let found {
                    port = found
                } else {
                    port = try await waitForActivePort(guest: guest, generation: generation)
                }
                let endpoints = try await endpointSelection(addresses: addresses, vmGateway: vmGateway,
                                                            port: port, generation: generation)
                try await startForwarder(port: port, guest: guest, addresses: endpoints.listenerAddresses,
                                         generation: generation)
                try await waitForHTTP(port: port, generation: generation)
                try checkStartup(generation)
                current = port
                reportEvent?(.endpoints(endpoints.urls))
            }
        } catch is CancellationError {
            return
        } catch {
            guard launchID == generation else { return }
            let report = reportEvent
            do {
                try await stop(graceful: true)
                report?(.failed("Core's HTTP endpoint failed: \(error.localizedDescription)"))
            } catch let cleanupError {
                report?(.failed("Core's HTTP endpoint failed: \(error.localizedDescription) Cleanup failed: \(cleanupError.localizedDescription)"))
            }
        }
    }

    private func waitForHTTP(port: UInt16, generation: UUID) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        let url = URL(string: "http://127.0.0.1:\(port)/")!
        var detail = "No HTTP response."
        while ContinuousClock.now < deadline {
            try checkStartup(generation)
            do {
                let (_, response) = try await session.data(from: url)
                if (response as? HTTPURLResponse)?.statusCode == 200 { return }
                if let status = (response as? HTTPURLResponse)?.statusCode {
                    detail = "HTTP \(status)."
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                detail = error.localizedDescription
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw RuntimeError.readinessTimedOut(detail)
    }

    private func checkStartup(_ generation: UUID) throws {
        try Task.checkCancellation()
        if let startupFailure { throw RuntimeError.startup(startupFailure) }
        guard launchID == generation, active != nil else { throw RuntimeError.exitedDuringStartup }
    }

    private func unexpectedExit(_ generation: UUID, message: String) async {
        guard launchID == generation else { return }
        if isStarting {
            startupFailure = message
            startupExited = true
            return
        }
        let report = reportEvent
        do {
            try await stop(graceful: false)
            report?(.failed(message))
        } catch {
            report?(.failed("\(message) Cleanup failed: \(error.localizedDescription)"))
        }
    }

    private func discoveryRelayFailed(_ generation: UUID, message: String) {
        guard launchID == generation else { return }
        reportEvent?(.discoveryWarning("Network discovery: \(message)"))
    }

    private func forwarderFailed(_ generation: UUID, message: String) async {
        guard launchID == generation else { return }
        if isStarting {
            startupFailure = "The LAN endpoint failed: \(message)"
            return
        }
        let report = reportEvent
        do {
            try await stop(graceful: true)
            report?(.failed("The LAN endpoint failed: \(message)"))
        } catch {
            report?(.failed("The LAN endpoint failed: \(message) Cleanup failed: \(error.localizedDescription)"))
        }
    }

    private func removeStaleRoots(in runs: URL) throws {
        for file in try FileManager.default.contentsOfDirectory(at: runs, includingPropertiesForKeys: nil) {
            guard file.pathExtension == "ext4", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil else { continue }
            try FileManager.default.removeItem(at: file)
        }
    }
}
