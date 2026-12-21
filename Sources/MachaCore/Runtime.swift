import Containerization
import ContainerizationExtras
import Darwin
import Foundation
import Network

public enum RuntimeEvent: Sendable {
    case progress(String)
    case downloadProgress(String, Double)
    case operationProgress([Double])
    case endpoints([String])
    case installedApps([InstalledApp])
    case coreUpdateAvailable(String?)
    case coreRestartRequired(Bool)
    case failed(String)
    case discoveryWarning(String)
    case bluetoothProxyStatus(BluetoothProxyStatus)
}

public protocol SupervisorRuntime: Sendable {
    func start(report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String]
    func stop() async throws
    func installedApps() async -> [InstalledApp]
    func startApp(_ slug: String) async throws
    func stopApp(_ slug: String) async throws
    func restartApp(_ slug: String) async throws
    func updateApp(_ slug: String) async throws
    func updateCore() async throws
}

public extension SupervisorRuntime {
    func installedApps() async -> [InstalledApp] { [] }
    func startApp(_ slug: String) async throws { throw SupervisorAppRuntimeError.unavailable }
    func stopApp(_ slug: String) async throws { throw SupervisorAppRuntimeError.unavailable }
    func restartApp(_ slug: String) async throws { throw SupervisorAppRuntimeError.unavailable }
    func updateApp(_ slug: String) async throws { throw SupervisorAppRuntimeError.unavailable }
    func updateCore() async throws { throw SupervisorAppRuntimeError.unavailable }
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
        case .anotherInstance: "Another macHA process is using this data directory."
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

private actor DownloadProgressTracker {
    private let message: String
    private let report: @Sendable (RuntimeEvent) -> Void
    private var downloaded: Int64 = 0
    private var total: Int64 = 0

    init(message: String, report: @escaping @Sendable (RuntimeEvent) -> Void) {
        self.message = message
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
        report(.downloadProgress(message, progress))
    }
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
    var network: VmnetNetwork?
    let guest: (any GuestRuntimeGuest)?
    var forwarder: PortForwarder?
    var discoveryRelay: MDNSRelay?
    var bluetoothProxy: BluetoothProxyService?
    var created = false
    var started = false
}

public actor MachaRuntime: SupervisorRuntime {
    static let minimumCoreVersion = CoreVersion.minimumSupportedString
    public static let imageReference = "ghcr.io/home-assistant/home-assistant:stable"
    private static let supervisorEnabled = true
    private let directory: URL
    private let lockFD: Int32
    private let session: URLSession
    private let supervisedActivation: Bool
    private let hostPortOverride: UInt16?
    private let preferences: MachaPreferences?
    private let coreUpdateChecker: CoreUpdateChecker
    private let macOSUpdateChecker: MacOSUpdateChecker
    private var installedCoreVersion: String = CoreVersion.minimumSupportedString
    private var sharedFolderOrigins: SharedFolderOrigins
    private var allowHostPowerControl: Bool
    private var bluetoothProxyEnabled: Bool
    private var serialPortConfigurations: [SerialPortConfiguration]
    public nonisolated let logs: LogStore
    private nonisolated let coreLog: SupervisorLog
    public nonisolated let supervisorLog: SupervisorLog
    private var active: ActiveInstance?
    private var lastCoreCPUSample: (usageUsec: UInt64, timestamp: ContinuousClock.Instant)?
    private var watcher: Task<Void, Never>?
    private var portWatcher: Task<Void, Never>?
    private var notificationWatcher: Task<Void, Never>?
    private var retentionWatcher: Task<Void, Never>?
    private var launchID: UUID?
    private var cleanupTask: Task<Void, Error>?
    private var cleanupFailure: String?
    private var reportEvent: (@Sendable (RuntimeEvent) -> Void)?
    private var isStarting = false
    private var startupFailure: String?
    private var startupExited = false
    private var supervisorSession: SupervisorRuntimeSession?
    private var guestFence: SupervisorGuestFence?
    private var guestBoot: UUID?
    private var supervisorNetwork: (guest: String, gateway: String, subnet: String)?

    public init(directory: URL) throws {
        try self.init(directory: directory, preferences: MachaPreferences())
    }

    public init(directory: URL, preferences: MachaPreferences) throws {
        try self.init(directory: directory, supervisedActivation: Self.supervisorEnabled, hostPortOverride: nil,
                      preferences: preferences)
    }

    init(directory: URL, supervisedActivation: Bool, hostPortOverride: UInt16?,
         preferences: MachaPreferences? = nil) throws {
        guard hostPortOverride != 0 else { throw RuntimeError.startup("The test listener port must be nonzero.") }
        self.directory = directory
        self.supervisedActivation = supervisedActivation
        self.hostPortOverride = hostPortOverride
        self.preferences = preferences
        self.sharedFolderOrigins = preferences?.sharedFolderOrigins ?? .default
        self.allowHostPowerControl = preferences?.allowHostPowerControl ?? false
        self.bluetoothProxyEnabled = preferences?.bluetoothProxyEnabled ?? false
        self.serialPortConfigurations = preferences?.serialPortConfigurations ?? []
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
                                maxBytes: preferences?.logMaxBytes ?? 1_048_576,
                                generations: preferences?.logGenerations ?? 3, coreLogProvider: {
                directory.appendingPathComponent("config/home-assistant.log")
            })
            coreLog = try SupervisorLog(store: logs)
            let supervisorLog = try SupervisorLog(directory: directory.appendingPathComponent("logs"),
                                                  maxBytes: preferences?.logMaxBytes ?? 1_048_576,
                                                  generations: preferences?.logGenerations ?? 3)
            self.supervisorLog = supervisorLog
            coreUpdateChecker = CoreUpdateChecker(report: { message in
                do { try supervisorLog.record(message) }
                catch { UnifiedLogging.supervisor.error("unable to write Core update warning") }
            })
            macOSUpdateChecker = MacOSUpdateChecker(report: { message in
                do { try supervisorLog.record(message) }
                catch { UnifiedLogging.supervisor.error("unable to write macOS update warning") }
            })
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

    public func updateSharedFolderOrigins(_ origins: SharedFolderOrigins) {
        sharedFolderOrigins = origins
    }

    public func updateAllowHostPowerControl(_ allow: Bool) {
        allowHostPowerControl = allow
    }

    public func updateBluetoothProxyEnabled(_ enabled: Bool) async {
        bluetoothProxyEnabled = enabled
        guard active != nil, hostPortOverride == nil else { return }
        if enabled {
            await startBluetoothProxyIfEnabled()
        } else {
            await stopBluetoothProxy()
        }
    }

    private func startBluetoothProxyIfEnabled() async {
        guard bluetoothProxyEnabled,
              active?.bluetoothProxy == nil,
              let network = supervisorNetwork else {
            return
        }
        let identity = BluetoothProxyService.defaultIdentity(directory: directory)
        let proxy = BluetoothProxyService(
            bindHost: network.gateway,
            preferredPort: BluetoothProxyService.defaultPort,
            allowedPeerIP: network.guest,
            identity: identity,
            onWarning: { [supervisorLog] message in
                do { try supervisorLog.record("Bluetooth proxy: \(message)") }
                catch { UnifiedLogging.supervisor.warning("Bluetooth proxy: \(message, privacy: .public)") }
            },
            onStatusChange: { [weak self] status in
                Task { await self?.handleBluetoothProxyStatus(status) }
            }
        )
        do {
            let port = try await proxy.start()
            guard active != nil, bluetoothProxyEnabled else {
                await proxy.stop()
                return
            }
            active?.bluetoothProxy = proxy
            active?.discoveryRelay?.publishLocalService(proxy.localServiceAnnouncement(port: port))
            try? supervisorLog.record("Bluetooth proxy listening on \(network.gateway):\(port) for \(network.guest).")
        } catch {
            let message = "Bluetooth proxy could not start: \(error.localizedDescription)"
            try? supervisorLog.record(message)
            reportEvent?(.bluetoothProxyStatus(BluetoothProxyStatus(
                isRunning: false,
                scannerState: .failed,
                scannerMode: .passive,
                connectedClients: 0,
                activeGATTConnections: 0,
                maxGATTConnections: 3,
                lastWarning: error.localizedDescription
            )))
            reportEvent?(.discoveryWarning(message))
        }
    }

    private func handleBluetoothProxyStatus(_ status: BluetoothProxyStatus) {
        reportEvent?(.bluetoothProxyStatus(status))
        if status.isRunning {
            try? supervisorLog.record("Bluetooth proxy status: \(status.summaryText)")
        }
    }

    private func stopBluetoothProxy() async {
        active?.discoveryRelay?.unpublishLocalService()
        guard let proxy = active?.bluetoothProxy else {
            reportEvent?(.bluetoothProxyStatus(.stopped))
            return
        }
        active?.bluetoothProxy = nil
        await proxy.stop()
        reportEvent?(.bluetoothProxyStatus(.stopped))
        try? supervisorLog.record("Bluetooth proxy stopped.")
    }

    public func updateSerialPortConfigurations(_ configurations: [SerialPortConfiguration]) {
        serialPortConfigurations = configurations.sorted { $0.devicePath < $1.devicePath }
    }

    public func start(report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String] {
        guard active == nil, launchID == nil, cleanupTask == nil else { throw RuntimeError.alreadyRunning }
        guard supervisedActivation else {
            return try await start(report: report, completingRestore: nil)
        }
        let decision = try SupervisorSetup.prepare(directory: directory)
        if decision == .existing {
            return try await start(report: report, completingRestore: nil)
        }
        return try await startSupervised(report: report, decision: decision, completingRestore: nil)
    }

    // The restore coordinator calls this only after the restore guest has
    // stopped and the candidate has been committed.
    func startRestoredCore(job: SupervisorJob, report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String] {
        try await startSupervised(report: report, decision: .ready, completingRestore: job)
    }

    private func startSupervised(
        report: @escaping @Sendable (RuntimeEvent) -> Void, decision: SupervisorSetup.Decision,
        completingRestore requestedRestore: SupervisorJob?, existingPermit: UUID? = nil,
        completingCoreUpdate coreUpdateJobID: UUID? = nil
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
        var permit: UUID?
        var restore = requestedRestore
        var createdSession = false
        do {
            if supervisorSession == nil {
                let boot = try SupervisorGuestFence.currentBoot()
                let fence = SupervisorGuestFence(directory: directory, boot: boot)
                let fenceState = try fence.inspect()
                if fenceState == .active { throw SupervisorGuestFenceError.rebootRequired }
                if decision == .initialize {
                    try SupervisorSetup.prepareConfiguration(directory: directory)
                }
                let runs = directory.appendingPathComponent("runs", isDirectory: true)
                let jobsDirectory = directory.appendingPathComponent("jobs", isDirectory: true)
                let backupDirectory = directory.appendingPathComponent("backups", isDirectory: true)
                for path in [runs, jobsDirectory, backupDirectory] {
                    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                }
                let jobs = try SupervisorJobs(
                    directory: jobsDirectory,
                    report: { message in
                        do { try self.supervisorLog.record(message) }
                        catch { UnifiedLogging.supervisor.error("unable to write Supervisor job log") }
                    },
                    onProgressChange: { [weak self] job in
                        Task { await self?.reportJobProgress(job) }
                    }
                )
                let storage = try SupervisorBackupStorage(directory: backupDirectory)
                report(.progress("Preparing the Linux kernel"))
                let kernel = try await GuestArtifacts.kernel(in: directory)
                let store = try ImageStore(path: directory.appendingPathComponent("images"))
                report(.progress("Preparing the guest runtime"))
                let initfs = try await GuestArtifacts.initFilesystem(store: store, directory: directory)
                let savedOptions = try SupervisorSetup.readOptions(directory: directory)
                let channel = savedOptions.channel ?? "stable"
                let repository = savedOptions.coreImage ?? CoreUpdateChecker.defaultImageRepository
                let hasSupportedSavedVersion = savedOptions.coreVersion.map(CoreVersion.isSupported) ?? false
                let legacyReference = CoreUpdateChecker.imageReference(for: "stable", repository: repository)
                let legacyImage: Image?
                let legacyImageVersion: String?
                if !hasSupportedSavedVersion,
                   let existing = try await store.getOrNil(reference: legacyReference) {
                    legacyImage = existing
                    let labels = try? await existing.config(for: .current).config?.labels
                    legacyImageVersion = Self.coreVersion(fromLabels: labels)
                } else {
                    legacyImage = nil
                    legacyImageVersion = nil
                }
                let configuredVersion = !hasSupportedSavedVersion
                    ? Self.readConfiguredCoreVersion(in: directory)
                    : nil
                let resolution = await Self.resolveStartupCore(
                    savedVersion: savedOptions.coreVersion,
                    repository: repository,
                    hasExistingLegacyImage: legacyImage != nil,
                    existingLegacyImageVersion: legacyImageVersion,
                    configuredVersion: configuredVersion,
                    fetchLatestVersion: { [coreUpdateChecker] in
                        await coreUpdateChecker.refreshBestEffort(channel: channel)
                    }
                )
                installedCoreVersion = resolution.version
                let image: Image
                if let reuseReference = resolution.reuseExistingReference, let legacyImage {
                    report(.progress("Preparing Home Assistant Core"))
                    if let tagged = try await store.getOrNil(reference: resolution.reference) {
                        image = tagged
                    } else if let tagged = try? await store.tag(existing: reuseReference, new: resolution.reference) {
                        image = tagged
                    } else {
                        image = legacyImage
                    }
                } else {
                    image = try await installedImage(store: store, reference: resolution.reference, report: report)
                }
                let imageDigest = try await image.descriptor(for: .current).digest
                if savedOptions.coreVersion != installedCoreVersion || savedOptions.coreImageDigest != imageDigest {
                    try? SupervisorSetup.saveCoreImage(version: installedCoreVersion, digest: imageDigest,
                                                       directory: directory)
                }
                let snapshots = try SnapshotManager(path: directory.appendingPathComponent("snapshots"),
                                                    capacityInBytes: 16 * 1024 * 1024 * 1024)
                _ = try await snapshots.unpack(image)
                try Task.checkCancellation()
                let apps = try SupervisorAppsEndpoint(
                    directory: directory.appendingPathComponent("apps", isDirectory: true)
                )
                let status = try SupervisorStatusEndpoint(
                    timezone: TimeZone.current.identifier,
                    directory: directory,
                    reconcileRepositories: { sources in
                        try await apps.reconcileRepositories(sources)
                    },
                    refreshUpdates: { [weak self] in
                        if let self {
                            await self.refreshCoreUpdates()
                            _ = await self.macOSUpdateChecker.refreshBestEffort(scan: true)
                        }
                        try await apps.refreshUpdates()
                    }
                ) { [weak self] in
                    guard let self else { throw RuntimeError.exitedDuringStartup }
                    let activeImage = await self.supervisorSession?.image ?? image
                    return try await self.supervisorFacts(image: activeImage, apps: apps)
                }
                let session = try await SupervisorRuntimeSession.start(
                    directory: directory, jobs: jobs, storage: storage, log: supervisorLog, coreLog: coreLog, status: status,
                    apps: apps, logMaxBytes: preferences?.logMaxBytes ?? 1_048_576,
                    logGenerations: preferences?.logGenerations ?? 3,
                    sharedFolderOrigins: { [weak self] in
                        await self?.sharedFolderOrigins ?? .default
                    },
                    serialPortConfigurations: { [weak self] in
                        await self?.serialPortConfigurations ?? []
                    },
                    isHostPowerControlEnabled: { [weak self] in
                        await self?.allowHostPowerControl ?? false
                    },
                    performHostPowerAction: { [weak self] action in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        try await self.performHostPowerAction(action)
                    },
                    core: { [weak self] in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        return try await self.currentCore()
                    },
                    store: store, image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
                    limits: .init(archiveBytes: 32 * 1024 * 1024 * 1024,
                                  expandedBytes: 64 * 1024 * 1024 * 1024, entries: 1_000_000),
                    output: coreLog, errors: coreLog,
                    notify: { [weak self] job in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        try await self.notifyCore(job, image: image)
                    },
                    restartRunningCore: { [weak self] safeMode in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        try await self.restartRunningCore(safeMode: safeMode)
                    },
                    startCore: { [weak self] in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        try await self.startStoppedCore()
                    },
                    stopRunningCore: { [weak self] in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        try await self.stopRunningCore()
                    },
                    updateCore: { [weak self] version, backup in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        try await self.updateCore(version: version, backup: backup)
                    },
                    coreStats: { [weak self] in
                        guard let self else { return .zero }
                        return try await self.coreStats()
                    },
                    coreSockets: { [weak self] in
                        guard let self else { return [] }
                        return await self.coreSockets()
                    },
                    stopCore: { [weak self] job in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        try await self.stopForRestore(job)
                    },
                    restartCore: { [weak self] job in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        try await self.restartForRestore(job)
                    },
                    finalizeRestore: { [weak self] job in
                        guard let self else { throw RuntimeError.exitedDuringStartup }
                        try await self.finalizeRestore(job)
                    },
                    restoreNeedsAttention: { [weak self] _, _ in
                        await self?.restoreNeedsAttention()
                    },
                    onAppsChange: { [weak self] installed in
                        Task { await self?.reportInstalledApps(installed) }
                    },
                    onCoreRestartRequired: { [weak self] required in
                        Task { await self?.reportCoreRestartRequired(required) }
                    }
                )
                supervisorSession = session
                createdSession = true
                Task { [macOSUpdateChecker] in
                    _ = await macOSUpdateChecker.refreshBestEffort(scan: false)
                }
                let outcome = try await session.service.reconcileAfterGuestsStopped(directory: directory)
                try await session.appRuntime.registry.recoverAfterGuestsStopped()
                report(.installedApps(await session.apps.installedApps()))
                if case .resumeRestoredCore(let job) = outcome { restore = job }
                if case .recoverable(let previousBoot) = fenceState {
                    try fence.clear(expectedBoot: previousBoot)
                }
                try fence.begin()
                guestFence = fence
                guestBoot = boot
                try removeStaleRoots(in: runs)
            }
            guard let session = supervisorSession else { throw RuntimeError.exitedDuringStartup }
            if let coreUpdateJobID {
                try await session.jobs.authorizeCoreUpdateLifecycle(coreUpdateJobID)
            } else if let restore, requestedRestore != nil {
                try await session.jobs.authorizeRestoreLifecycle(restore.id)
            } else if restore == nil {
                if let existingPermit {
                    try await session.jobs.authorizeLifecycleChange(existingPermit)
                } else {
                    permit = try await session.jobs.beginLifecycleChange()
                }
            }
            try SupervisorRestoreJournal.requireClearForStartup(directory: directory, completingRestore: restore)
            if decision == .initialize {
                guard restore == nil else { throw SupervisorRestoreJournalError.recoveryRequired }
                report(.progress("Initializing Supervisor backup settings"))
                _ = try await launchSupervisedGuest(session, generation: generation, initializing: true, restore: nil)
                _ = try currentCore()
                _ = try await CoreSupervisorControl.run(
                    socket: session.coreSocket,
                    request: Data(#"{"operation":"initialize_backup"}"#.utf8),
                    timeoutSeconds: 210
                )
                try await stopActive(graceful: true, requireSuccessfulExit: true)
                try SupervisorSetup.finish(directory: directory)
            }
            report(.progress("Starting Core"))
            let (guest, gateway, addresses) = try await launchSupervisedGuest(
                session, generation: generation, initializing: false, restore: restore
            )
            watcher = Task { [weak self, container = active!.container] in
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
            let endpoints = try await endpointSelection(addresses: addresses, vmGateway: gateway,
                                                        port: port, generation: generation)
            try await startForwarder(port: port, guest: guest, addresses: endpoints.listenerAddresses,
                                     generation: generation)
            try await waitForHTTP(port: port, generation: generation)
            try checkStartup(generation)
            await session.resolution.clearCoreRestartRequired()
            report(.coreRestartRequired(false))
            if restore != nil {
                _ = try currentCore()
                _ = try await CoreSupervisorControl.run(
                    socket: session.coreSocket,
                    request: Data(#"{"operation":"wait_running"}"#.utf8),
                    timeoutSeconds: 210
                )
                try checkStartup(generation)
            }
            if let restore, requestedRestore == nil {
                try await session.service.finishResumedRestore(restore, directory: directory)
            }
            try await session.appRuntime.activate()
            await session.appRuntime.startAutoBootApps()
            if let permit {
                try await session.jobs.endLifecycleChange(permit)
            }
            portWatcher = Task { [weak self] in
                await self?.monitorPort(port, guest: guest, addresses: addresses,
                                        vmGateway: gateway, generation: generation)
            }
            notificationWatcher = Task { [weak self] in
                await self?.retrySupervisorNotifications(session, generation: generation)
            }
            retentionWatcher = Task { [weak self] in
                await self?.expireSupervisorBackups(session, generation: generation)
            }
            if requestedRestore != nil { report(.endpoints(endpoints.urls)) }
            return endpoints.urls
        } catch {
            let original = error
            do {
                try await stopActive(graceful: !startupExited)
                launchID = nil
                if let permit, let session = supervisorSession {
                    try await session.jobs.endLifecycleChange(permit)
                }
                if createdSession, restore == nil, let session = supervisorSession {
                    try await session.stop()
                    supervisorSession = nil
                    if let fence = guestFence, let boot = guestBoot {
                        try fence.clear(expectedBoot: boot)
                    }
                    guestFence = nil
                    guestBoot = nil
                }
            } catch {
                throw RuntimeError.cleanup("\(original.localizedDescription) Cleanup also failed: \(error.localizedDescription)")
            }
            if original is CancellationError || Task.isCancelled { throw CancellationError() }
            throw original
        }
    }

    private func launchSupervisedGuest(
        _ session: SupervisorRuntimeSession, generation: UUID, initializing: Bool, restore: SupervisorJob?
    ) async throws -> (guest: String, gateway: String, addresses: [String]) {
        let sessionImage = await session.image
        guard let imageConfig = try await sessionImage.config(for: .current).config else {
            throw RuntimeError.imageConfiguration
        }
        let runs = directory.appendingPathComponent("runs", isDirectory: true)
        let rootPath = runs.appendingPathComponent("\(UUID().uuidString).ext4")
        do {
            var mounts: [GuestMountSpecification] = [
                .share(source: try SupervisorConfigurationLayout.configuration(directory: directory).path,
                       destination: "/config")
            ]
            for folder in [SupervisorAppMapping.Folder.ssl, .share, .media] {
                let source = try SupervisorSharedFolders.prepare(folder, in: directory, origins: sharedFolderOrigins)
                mounts.append(.share(source: source.path, destination: "/\(folder.rawValue)"))
                let mountUsage: SupervisorMount.Usage? = switch folder {
                case .media: .media
                case .share: .share
                default: nil
                }
                if let mountUsage {
                    let activeMounts = await session.mounts.activeSharedMounts(for: mountUsage)
                    for sharedMount in activeMounts {
                        try SupervisorSharedFolders.prepareNestedMountpoint(name: sharedMount.name, in: source)
                        mounts.append(.share(
                            source: sharedMount.url.path,
                            destination: "/\(folder.rawValue)/\(sharedMount.name)",
                            readOnly: sharedMount.readOnly
                        ))
                    }
                }
            }
            let restoreEnvironment = Self.restoreEnvironment(
                LinuxProcessConfiguration(from: imageConfig).environmentVariables,
                job: restore
            )
            var environment: [String: String] = [:]
            for item in restoreEnvironment {
                guard let separator = item.firstIndex(of: "=") else { continue }
                let key = String(item[..<separator])
                let value = String(item[item.index(after: separator)...])
                if !key.isEmpty { environment[key] = value }
            }
            environment["SUPERVISOR"] = ""
            environment["SUPERVISOR_SOCKET"] = SupervisedCoreConfiguration.supervisorSocket
            environment["SUPERVISOR_CORE_API_SOCKET"] = SupervisedCoreConfiguration.coreSocket
            environment["HA_DUPLICATE_LOG_FILE"] = "1"
            environment["TZ"] = await session.status.currentTimezone
            environment["SETUP_PORT"] = String(await session.status.currentCorePort ?? 8123)
            let runtime = ContainerGuestRuntime(
                store: session.store,
                snapshots: session.snapshots,
                kernel: session.kernel,
                initfs: session.initfs
            )
            let coreSerialPorts: [GuestSerialPortSpecification]
            if initializing {
                coreSerialPorts = []
            } else {
                let configured = self.serialPortConfigurations
                let hostDevices = HostUSBSerialDevices.discover()
                let installedRecords = (try? await session.appRuntime.registry.all()) ?? []
                let reservedAppDevices = Self.reservedAppSerialDevices(
                    records: installedRecords,
                    hostDevices: hostDevices
                )
                coreSerialPorts = await Self.prepareCoreSerialPorts(
                    configured: configured,
                    hostDevices: hostDevices,
                    reservedAppDevices: reservedAppDevices,
                    registry: session.serialPortRegistry,
                    report: { [supervisorLog] message in
                        do { try supervisorLog.record(message) }
                        catch { UnifiedLogging.supervisor.error("unable to write Core serial port warning") }
                    }
                )
            }
            let spec = GuestSpecification(
                identifier: "macha-\(UUID().uuidString.lowercased())",
                imageReference: sessionImage.reference,
                imageDigest: sessionImage.digest,
                runsDirectory: runs,
                process: GuestProcessSpecification(
                    arguments: [],
                    environment: environment,
                    hostname: "macha",
                    useInit: false,
                    dropNetAdmin: initializing,
                    stdout: .writer { data in try self.coreLog.write(data) },
                    stderr: .writer { data in try self.coreLog.write(data) }
                ),
                resources: GuestResources(
                    cpus: 4,
                    memoryBytes: 1024 * 1024 * 1024
                ),
                mounts: mounts,
                sockets: [
                    GuestSocketSpecification(
                        source: session.socket,
                        destination: URL(fileURLWithPath: SupervisedCoreConfiguration.supervisorSocket),
                        direction: .into
                    ),
                    GuestSocketSpecification(
                        source: URL(fileURLWithPath: SupervisedCoreConfiguration.coreSocket),
                        destination: session.coreSocket,
                        direction: .outOf
                    )
                ],
                serialPorts: coreSerialPorts,
                network: GuestNetworkSpecification(
                    identifierPrefix: "macha",
                    gatewayEnvironmentKey: "SUPERVISOR",
                    isolated: initializing
                )
            )
            let guestInstance = try await runtime.prepare(spec)
            try await guestInstance.create()
            try await guestInstance.start()
            guard let container = await (guestInstance as? ContainerGuest)?.linuxContainer() else {
                try await guestInstance.stop(graceful: false)
                throw RuntimeError.imageConfiguration
            }
            active = ActiveInstance(id: spec.identifier, rootfs: rootPath, container: container,
                                    network: nil, guest: guestInstance)
            active?.created = true
            active?.started = true
            try checkStartup(generation)
            let guest = try await guestInstance.address()
            guard let gatewayAddress = await (guestInstance as? ContainerGuest)?.gatewayAddress() else {
                throw RuntimeError.missingInterface
            }
            let gateway = gatewayAddress
            let addresses = try hostPortOverride == nil ? localAddresses() : ["127.0.0.1"]
            let subnet = await (guestInstance as? ContainerGuest)?.subnetDescription() ?? ""
            supervisorNetwork = (guest, gateway, subnet)
            if !initializing && hostPortOverride == nil {
                do {
                    let relay = try MDNSRelay(gateway: gateway, guest: guest) { [weak self] message in
                        Task { await self?.discoveryRelayFailed(generation, message: message) }
                    }
                    active?.discoveryRelay = relay
                } catch {
                    reportEvent?(.discoveryWarning("Network discovery is unavailable: \(error.localizedDescription)"))
                }
                await startBluetoothProxyIfEnabled()
            }
            try checkStartup(generation)
            return (guest, gateway, addresses)
        } catch {
            await session.serialPortRegistry.releaseAll(for: Self.coreSerialPortOwner)
            let original = error
            do { try await stopActive(graceful: false) }
            catch {
                throw RuntimeError.cleanup("\(original.localizedDescription) Cleanup also failed: \(error.localizedDescription)")
            }
            throw original
        }
    }

    static let coreSerialPortOwner = "core"

    static func reservedAppSerialDevices(
        records: [SupervisorAppRecord],
        hostDevices: [HostSerialDeviceInfo]
    ) -> [String: String] {
        var reserved: [String: String] = [:]
        for record in records where record.usesUART {
            let requested = SerialPortDeviceSelection.resolveRequestedDevicePaths(
                from: record.options,
                hostDevices: hostDevices
            )
            for path in requested where reserved[path] == nil {
                reserved[path] = record.slug
            }
        }
        return reserved
    }

    static func prepareCoreSerialPorts(
        configured: [SerialPortConfiguration],
        hostDevices: [HostSerialDeviceInfo],
        reservedAppDevices: [String: String] = [:],
        registry: SerialPortRegistry,
        report: @escaping @Sendable (String) -> Void
    ) async -> [GuestSerialPortSpecification] {
        guard !configured.isEmpty else { return [] }
        let byPath = Dictionary(uniqueKeysWithValues: configured.map { ($0.devicePath, $0) })
        let hostDeviceInfoByPath = Dictionary(uniqueKeysWithValues: hostDevices.map { ($0.devicePath, $0) })

        var candidatePaths: [String] = []
        for item in configured {
            if let appSlug = reservedAppDevices[item.devicePath] {
                report("Home Assistant Core skipping serial device \(item.devicePath): configured for app \(appSlug).")
                continue
            }
            candidatePaths.append(item.devicePath)
        }
        guard !candidatePaths.isEmpty else { return [] }

        let (claimed, skipped) = await registry.claimAvailable(
            candidatePaths,
            for: coreSerialPortOwner
        )
        for item in skipped {
            report("Home Assistant Core skipping serial device \(item.path): already in use by \(item.owner).")
        }
        return claimed.compactMap { path in
            guard let config = byPath[path] else { return nil }
            let aliases = hostDeviceInfoByPath[path]?.byID.map { [$0] } ?? []
            return GuestSerialPortSpecification(
                devicePath: config.devicePath,
                baudRate: config.baudRate,
                guestAliases: aliases,
                optional: true,
                onDisconnect: { devicePath, reason in
                    report("Home Assistant Core serial device \(devicePath) disconnected: \(reason)")
                },
                onReconnect: { devicePath in
                    report("Home Assistant Core serial device \(devicePath) reconnected.")
                },
                onError: { devicePath, reason in
                    Task { await registry.release([devicePath], for: Self.coreSerialPortOwner) }
                    report("Home Assistant Core could not open serial device \(devicePath): \(reason)")
                }
            )
        }
    }

    private func currentCore() throws -> LinuxContainer {
        guard let instance = active, instance.started else { throw RuntimeError.exitedDuringStartup }
        return instance.container
    }

    private func refreshCoreUpdates() async {
        let channel: String
        if let session = supervisorSession {
            channel = await session.status.currentChannel
        } else {
            channel = (try? SupervisorSetup.readOptions(directory: directory).channel) ?? "stable"
        }
        _ = await coreUpdateChecker.refreshBestEffort(channel: channel)
        await emitCoreUpdateAvailability()
    }

    private func emitCoreUpdateAvailability() async {
        let latest = await coreUpdateChecker.currentLatestVersion()
        let available: String? = if let latest, CoreVersion.isNewer(latest, than: installedCoreVersion) {
            latest
        } else {
            nil
        }
        reportEvent?(.coreUpdateAvailable(available))
    }

    private func supervisorFacts(image: Image, apps: SupervisorAppsEndpoint) async throws -> SupervisorStatusEndpoint.Facts {
        guard let network = supervisorNetwork else { throw RuntimeError.exitedDuringStartup }
        let filesystem = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let total = (filesystem[.systemSize] as? NSNumber)?.doubleValue,
              let free = (filesystem[.systemFreeSize] as? NSNumber)?.doubleValue else {
            throw RuntimeError.startup("Unable to read storage capacity.")
        }
        let summary = try await apps.supervisorSummary()
        let latestCoreVersion = await coreUpdateChecker.currentLatestVersion()
        let latestOSVersion = await macOSUpdateChecker.currentLatestVersion()
        let internet = await coreUpdateChecker.internetAvailable()
        let gib = Double(1024 * 1024 * 1024)
        return .init(supervisorVersion: "0.1.0", coreVersion: installedCoreVersion,
                     coreVersionLatest: latestCoreVersion, image: image.digest,
                     guestAddress: network.guest, gateway: network.gateway, subnet: network.subnet,
                     hostname: Host.current().localizedName ?? "macha",
                     operatingSystem: SupervisorStatusEndpoint.hostOperatingSystemString(),
                     osVersionLatest: latestOSVersion,
                     architecture: "aarch64", port: 8123, ssl: false, diskFree: free / gib,
                     diskTotal: total / gib, diskUsed: (total - free) / gib,
                     healthy: cleanupFailure == nil, internetAvailable: internet,
                     addons: summary.addons, addonsRepositories: summary.repositories,
                     features: ["mount", "disk"] + (allowHostPowerControl ? ["reboot", "shutdown"] : []))
    }

    private func performHostPowerAction(_ action: HostPowerAction) async throws {
        do { try supervisorLog.record("Host \(action.rawValue) requested by Home Assistant") }
        catch { UnifiedLogging.supervisor.error("unable to write host power log") }
        try? await Task.sleep(for: .milliseconds(250))
        do {
            try await stop()
            try SupervisorHostEndpoint.sendLoginWindowPowerEvent(action)
        } catch {
            do { try supervisorLog.record("Host \(action.rawValue) failed: \(error.localizedDescription)") }
            catch { UnifiedLogging.supervisor.error("unable to write host power failure log") }
            reportEvent?(.failed(error.localizedDescription))
            throw error
        }
    }

    private func notifyCore(_ job: SupervisorJob, image: Image) async throws {
        _ = try currentCore()
        guard let session = supervisorSession else { throw RuntimeError.exitedDuringStartup }
        _ = try await CoreSupervisorControl.run(socket: session.coreSocket,
                                                request: SupervisorJobEndpoint.event(for: job))
    }

    private func retrySupervisorNotifications(_ session: SupervisorRuntimeSession, generation: UUID) async {
        var reportedFailure = false
        while !Task.isCancelled, launchID == generation {
            do {
                try await session.service.retryNotifications()
                reportedFailure = false
            } catch {
                if !reportedFailure {
                    do { try supervisorLog.record("Supervisor job notifications will be retried.") }
                    catch { UnifiedLogging.supervisor.error("unable to write Supervisor notification warning") }
                    reportedFailure = true
                }
            }
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
        }
    }

    private func expireSupervisorBackups(_ session: SupervisorRuntimeSession, generation: UUID) async {
        while !Task.isCancelled, launchID == generation {
            do {
                let permit = try await session.jobs.beginLifecycleChange()
                do {
                    try await session.storage.expireCloudBackups(olderThan: Date().addingTimeInterval(-48 * 60 * 60))
                    try await session.jobs.endLifecycleChange(permit)
                } catch {
                    do { try await session.jobs.endLifecycleChange(permit) }
                    catch { UnifiedLogging.supervisor.error("unable to release backup retention permit") }
                    throw error
                }
            } catch SupervisorJobError.busy {
                // Retry when the current operation has finished.
            } catch {
                do { try supervisorLog.record("Temporary backup cleanup failed: \(error.localizedDescription)") }
                catch { UnifiedLogging.supervisor.error("unable to write backup retention warning") }
            }
            do { try await Task.sleep(for: .seconds(3600)) }
            catch { return }
        }
    }

    private func stopForRestore(_ job: SupervisorJob) async throws {
        guard let session = supervisorSession else { throw SupervisorJobError.invalidTransition }
        try await session.jobs.authorizeRestoreLifecycle(job.id)
        reportEvent?(.progress("Restoring Home Assistant"))
        try await session.appRuntime.suspend()
        try await stopActive(graceful: true)
        launchID = nil
    }

    func restartRunningCore(safeMode: Bool = false) async throws {
        guard let session = supervisorSession, let report = reportEvent,
              active != nil, launchID != nil, !isStarting, cleanupTask == nil else {
            throw RuntimeError.exitedDuringStartup
        }
        let permit = try await session.jobs.beginLifecycleChange()
        var stopped = false
        do {
            guard active != nil, launchID != nil, !isStarting else { throw RuntimeError.exitedDuringStartup }
            try SupervisorRestoreJournal.requireClearForStartup(directory: directory, completingRestore: nil)
            report(.progress("Restarting Core"))
            stopped = true
            try await stopActive(graceful: true)
            launchID = nil
            if safeMode {
                try Self.createSafeModeMarker(in: directory)
            }
            let endpoints = try await startSupervised(report: report, decision: .ready,
                                                      completingRestore: nil, existingPermit: permit)
            try await session.jobs.endLifecycleChange(permit)
            report(.endpoints(endpoints))
        } catch {
            let original = error
            UnifiedLogging.supervisor.error("Core restart failed: \(original.localizedDescription, privacy: .public)")
            do { try await session.jobs.endLifecycleChange(permit) }
            catch { throw RuntimeError.cleanup("\(original.localizedDescription) Lifecycle permit cleanup failed.") }
            if stopped { report(.failed("Core restart failed. Open Logs for details.")) }
            throw original
        }
    }

    struct StartupCoreResolution: Equatable, Sendable {
        let version: String
        let reference: String
        let reuseExistingReference: String?
    }

    static func readConfiguredCoreVersion(in directory: URL) -> String? {
        let versionFile = directory
            .appendingPathComponent("config", isDirectory: true)
            .appendingPathComponent(".HA_VERSION")
        guard let contents = try? String(contentsOf: versionFile, encoding: .utf8) else {
            return nil
        }
        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = CoreVersion(trimmed), parsed.isSupported else {
            return nil
        }
        return parsed.rawValue
    }

    static func coreVersion(fromLabels labels: [String: String]?) -> String? {
        guard let labels else { return nil }
        for key in ["io.hass.version", "org.opencontainers.image.version"] {
            if let raw = labels[key], let parsed = CoreVersion(raw), parsed.isSupported {
                return parsed.rawValue
            }
        }
        return nil
    }

    static func resolveStartupCore(
        savedVersion: String?,
        repository: String = CoreUpdateChecker.defaultImageRepository,
        hasExistingLegacyImage: Bool,
        existingLegacyImageVersion: String?,
        configuredVersion: String?,
        fetchLatestVersion: () async -> String?
    ) async -> StartupCoreResolution {
        if let savedVersion, CoreVersion.isSupported(savedVersion) {
            return StartupCoreResolution(
                version: savedVersion,
                reference: CoreUpdateChecker.imageReference(for: savedVersion, repository: repository),
                reuseExistingReference: nil
            )
        }
        if hasExistingLegacyImage {
            let version = existingLegacyImageVersion
                ?? configuredVersion
                ?? CoreVersion.minimumSupportedString
            return StartupCoreResolution(
                version: version,
                reference: CoreUpdateChecker.imageReference(for: version, repository: repository),
                reuseExistingReference: CoreUpdateChecker.imageReference(for: "stable", repository: repository)
            )
        }
        if let configuredVersion, CoreVersion.isSupported(configuredVersion) {
            return StartupCoreResolution(
                version: configuredVersion,
                reference: CoreUpdateChecker.imageReference(for: configuredVersion, repository: repository),
                reuseExistingReference: nil
            )
        }
        if let latest = await fetchLatestVersion(), CoreVersion.isSupported(latest) {
            return StartupCoreResolution(
                version: latest,
                reference: CoreUpdateChecker.imageReference(for: latest, repository: repository),
                reuseExistingReference: nil
            )
        }
        return StartupCoreResolution(
            version: CoreVersion.minimumSupportedString,
            reference: CoreUpdateChecker.imageReference(for: "stable", repository: repository),
            reuseExistingReference: nil
        )
    }

    static func resolveCoreUpdateTarget(
        requestedVersion: String?,
        installedVersion: String,
        latestVersion: String?
    ) throws -> String {
        let rawTarget: String
        if let requestedVersion {
            let trimmed = requestedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw SupervisorCoreControlError.unsupported("Invalid Home Assistant Core version")
            }
            rawTarget = trimmed
        } else if let latestVersion, !latestVersion.isEmpty {
            rawTarget = latestVersion
        } else {
            throw SupervisorCoreControlError.unsupported("Unable to determine the latest Home Assistant Core version")
        }
        guard CoreVersion.isSupported(rawTarget) else {
            throw SupervisorCoreControlError.unsupported(
                "Home Assistant Core \(rawTarget) is below the minimum supported version \(CoreVersion.minimumSupportedString)"
            )
        }
        guard rawTarget != installedVersion else {
            throw SupervisorCoreControlError.unsupported("Home Assistant Core is already on version \(rawTarget)")
        }
        return rawTarget
    }

    public func updateCore(version requestedVersion: String? = nil, backup: Bool = false) async throws {
        guard let session = supervisorSession, let report = reportEvent,
              active != nil, launchID != nil, !isStarting, cleanupTask == nil else {
            throw RuntimeError.exitedDuringStartup
        }
        try SupervisorRestoreJournal.requireClearForStartup(directory: directory, completingRestore: nil)

        let job = try await session.jobs.start(.coreUpdate)
        var stoppedForSwap = false
        let previousVersion = installedCoreVersion
        let previousImage = await session.image

        do {
            let channel = await session.status.currentChannel
            let latestVersion: String?
            if requestedVersion == nil {
                latestVersion = try await coreUpdateChecker.refresh(channel: channel)
            } else {
                latestVersion = await coreUpdateChecker.currentLatestVersion()
            }
            let targetVersion = try Self.resolveCoreUpdateTarget(
                requestedVersion: requestedVersion,
                installedVersion: previousVersion,
                latestVersion: latestVersion
            )

            let repository = await session.status.currentCoreImage ?? CoreUpdateChecker.defaultImageRepository
            let reference = CoreUpdateChecker.imageReference(for: targetVersion, repository: repository)
            _ = await session.jobs.updateProgress(job.id, progress: 10, stage: "downloading")
            report(.progress("Downloading Home Assistant Core \(targetVersion)"))
            let newImage = try await installedImage(store: session.store, reference: reference, report: report)
            guard try await newImage.config(for: .current).config != nil else {
                throw RuntimeError.imageConfiguration
            }
            let newDigest = try await newImage.descriptor(for: .current).digest
            _ = await session.jobs.updateProgress(job.id, progress: 65, stage: "downloading")

            if backup {
                _ = await session.jobs.updateProgress(job.id, progress: 70, stage: "backup")
                report(.progress("Backing up Home Assistant Core before update"))
                try await createCorePreUpdateBackup(
                    session: session, image: previousImage, coreVersion: previousVersion
                )
            }

            _ = await session.jobs.updateProgress(job.id, progress: 85, stage: "restarting")
            report(.progress("Updating Home Assistant Core to \(targetVersion)"))
            stoppedForSwap = true
            try await stopActive(graceful: true)
            launchID = nil

            await session.updateImage(newImage)
            installedCoreVersion = targetVersion

            let endpoints = try await startSupervised(
                report: report, decision: .ready, completingRestore: nil, completingCoreUpdate: job.id
            )
            try SupervisorSetup.saveCoreImage(version: targetVersion, digest: newDigest, directory: directory)
            let completed = try await session.jobs.succeed(job.id, reference: targetVersion)
            try? await notifyCore(completed, image: newImage)
            report(.endpoints(endpoints))
            await emitCoreUpdateAvailability()
        } catch {
            let original = error
            var rolledBack = false
            if stoppedForSwap {
                await session.updateImage(previousImage)
                installedCoreVersion = previousVersion
                report(.progress("Rolling back Home Assistant Core to \(previousVersion)"))
                try? await stopActive(graceful: false)
                launchID = nil
                if let endpoints = try? await startSupervised(
                    report: report, decision: .ready, completingRestore: nil, completingCoreUpdate: job.id
                ) {
                    rolledBack = true
                    report(.endpoints(endpoints))
                } else {
                    report(.failed("Core update failed and rollback could not restart Core. Open Logs for details."))
                }
            }
            let failed = try? await session.jobs.fail(job.id, message: original.localizedDescription)
            if let failed, (!stoppedForSwap || rolledBack) {
                try? await notifyCore(failed, image: previousImage)
            }
            throw original
        }
    }

    private func createCorePreUpdateBackup(
        session: SupervisorRuntimeSession, image: Image, coreVersion: String
    ) async throws {
        let backupSlug = String(UUID().uuidString.lowercased().prefix(8))
        let options = SupervisorBackupRequest(
            type: .partial, name: "core_\(coreVersion)",
            password: nil, compressed: true,
            includeHomeAssistant: true, includeDatabase: true,
            folders: [], addons: [], background: false,
            locations: [.local], extra: [:], filename: nil
        )
        let archiveRequest = try options.archiveInput(
            slug: backupSlug, date: Date(), resolvedAddons: [], repositories: []
        )
        let maxArchiveBytes: UInt64 = 32 * 1024 * 1024 * 1024
        let maxExpandedBytes: Int64 = 64 * 1024 * 1024 * 1024
        let maxEntries = 1_000_000
        let workspaceID = UUID()
        let workspace = try await session.storage.createWorkspace(job: workspaceID, slug: backupSlug, location: .local)
        let output = workspace.appendingPathComponent("output", isDirectory: true)
        let config = try SupervisorConfigurationLayout.configuration(directory: directory)
        do {
            try await SupervisorBackupPipeline.archive(
                coreSocket: session.coreSocket, image: image, workspace: output,
                config: config, ssl: nil, folders: [:], addons: [],
                includeHomeAssistant: true, coreVersion: coreVersion,
                request: archiveRequest, maxArchiveBytes: maxArchiveBytes
            )
            let inspection = try SupervisorBackupMetadataInspector.inspect(
                workspace: output, maxArchiveBytes: maxArchiveBytes
            )
            _ = try await BackupArchiveValidator.validateWithTimeout(
                workspace: output, seal: inspection.seal, password: nil,
                maxEntries: maxEntries, maxBytes: maxExpandedBytes,
                currentCoreVersion: coreVersion
            )
            try await session.storage.publishInspected(
                job: workspaceID, provisional: backupSlug, location: .local,
                inspection: inspection, maxArchiveBytes: maxArchiveBytes
            )
        } catch {
            try? await session.storage.discardWorkspaceIfPresent(job: workspaceID)
            throw error
        }
    }

    func startStoppedCore() async throws {
        if active != nil { throw SupervisorCoreControlError.alreadyRunning }
        guard let session = supervisorSession, let report = reportEvent,
              !isStarting, cleanupTask == nil else {
            throw RuntimeError.exitedDuringStartup
        }
        let permit = try await session.jobs.beginLifecycleChange()
        do {
            if active != nil { throw SupervisorCoreControlError.alreadyRunning }
            try SupervisorRestoreJournal.requireClearForStartup(directory: directory, completingRestore: nil)
            report(.progress("Starting Core"))
            let endpoints = try await startSupervised(report: report, decision: .ready,
                                                      completingRestore: nil, existingPermit: permit)
            try await session.jobs.endLifecycleChange(permit)
            report(.endpoints(endpoints))
        } catch {
            let original = error
            do { try await session.jobs.endLifecycleChange(permit) }
            catch { throw RuntimeError.cleanup("\(original.localizedDescription) Lifecycle permit cleanup failed.") }
            throw original
        }
    }

    func stopRunningCore() async throws {
        if active == nil { throw SupervisorCoreControlError.notRunning }
        guard let session = supervisorSession, let report = reportEvent,
              !isStarting, cleanupTask == nil else {
            throw RuntimeError.exitedDuringStartup
        }
        let permit = try await session.jobs.beginLifecycleChange()
        do {
            guard active != nil else { throw SupervisorCoreControlError.notRunning }
            report(.progress("Stopping Core"))
            try await stopActive(graceful: true)
            launchID = nil
            lastCoreCPUSample = nil
            try await session.jobs.endLifecycleChange(permit)
        } catch {
            let original = error
            do { try await session.jobs.endLifecycleChange(permit) }
            catch { throw RuntimeError.cleanup("\(original.localizedDescription) Lifecycle permit cleanup failed.") }
            throw original
        }
    }

    func coreStats() async throws -> SupervisorAppStats {
        guard let container = active?.container else { return .zero }
        let raw = try await container.statistics(categories: .all)
        let now = ContinuousClock.now
        let cpuPercent: Double
        if let cpu = raw.cpu {
            if let previous = lastCoreCPUSample, cpu.usageUsec >= previous.usageUsec {
                let elapsed = previous.timestamp.duration(to: now)
                let elapsedUsec = Double(elapsed.components.seconds) * 1_000_000.0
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
            lastCoreCPUSample = (cpu.usageUsec, now)
        } else {
            cpuPercent = 0.0
        }
        let memoryUsage = raw.memory?.usageBytes ?? 0
        let memoryLimit = raw.memory?.limitBytes ?? 0
        let memoryPercent: Double = memoryLimit > 0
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
            cpuUsage: (raw.cpu?.usageUsec ?? 0) * 1_000,
            cpuSystemUsage: (raw.cpu?.systemUsec ?? 0) * 1_000,
            onlineCPUs: 4,
            memoryUsage: memoryUsage,
            memoryLimit: memoryLimit,
            memoryPercent: memoryPercent,
            networkRx: networkRx,
            networkTx: networkTx,
            blkRead: blkRead,
            blkWrite: blkWrite
        )
    }

    func coreSockets() -> [CoreSocketInfo] {
        guard let session = supervisorSession else { return [] }
        return [
            CoreSocketInfo(path: session.coreSocket.path, type: "unix"),
            CoreSocketInfo(path: session.socket.path, type: "unix")
        ]
    }

    private static func createSafeModeMarker(in directory: URL) throws {
        let configPath = try SupervisorConfigurationLayout.configuration(directory: directory).path
        let config = open(configPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard config >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(config) }
        let fd = openat(config, "safe-mode", O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0, fsync(config) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    #if DEBUG
    func supervisorRouterForTesting() throws -> SupervisorRouter {
        guard let session = supervisorSession else { throw RuntimeError.exitedDuringStartup }
        return session.service.router
    }

    func supervisorCoreSocketForTesting() throws -> URL {
        guard let session = supervisorSession else { throw RuntimeError.exitedDuringStartup }
        return session.coreSocket
    }

    func appRuntimeForTesting() throws -> (SupervisorAppRuntime, String) {
        guard let session = supervisorSession, let network = supervisorNetwork else {
            throw RuntimeError.exitedDuringStartup
        }
        return (session.appRuntime, network.gateway)
    }
    #endif

    private func restartForRestore(_ job: SupervisorJob) async throws {
        guard let report = reportEvent else { throw SupervisorJobError.invalidTransition }
        _ = try await startRestoredCore(job: job, report: report)
    }

    private func finalizeRestore(_ job: SupervisorJob) throws {
        try SupervisorRestoreJournal(directory: directory).finalize(job: job)
    }

    private func restoreNeedsAttention() {
        reportEvent?(.failed("Restore requires manual recovery. Restart the Mac before retrying."))
    }

    private func reportInstalledApps(_ installed: [InstalledApp]) {
        reportEvent?(.installedApps(installed))
    }

    private func reportCoreRestartRequired(_ required: Bool) {
        reportEvent?(.coreRestartRequired(required))
    }

    private func reportJobProgress(_ job: SupervisorJob?) {
        guard let job, job.state == .running, let progress = job.progress else {
            reportEvent?(.operationProgress([]))
            return
        }
        if job.kind == .coreUpdate && job.stage == "downloading" {
            reportEvent?(.operationProgress([]))
            return
        }
        reportEvent?(.operationProgress([Double(min(max(progress, 0), 100)) / 100.0]))
    }

    public func startApp(_ slug: String) async throws {
        guard let session = supervisorSession else { throw SupervisorAppRuntimeError.unavailable }
        try await session.appRuntime.start(slug)
    }

    public func stopApp(_ slug: String) async throws {
        guard let session = supervisorSession else { throw SupervisorAppRuntimeError.unavailable }
        try await session.appRuntime.stop(slug)
    }

    public func restartApp(_ slug: String) async throws {
        guard let session = supervisorSession else { throw SupervisorAppRuntimeError.unavailable }
        try await session.appRuntime.restart(slug)
    }

    public func updateApp(_ slug: String) async throws {
        guard let session = supervisorSession else { throw SupervisorAppRuntimeError.unavailable }
        try await session.apps.updateApp(slug)
        let apps = await session.apps.installedApps()
        reportEvent?(.installedApps(apps))
    }

    public func updateCore() async throws {
        try await updateCore(version: nil, backup: false)
    }

    public func installedApps() async -> [InstalledApp] {
        if let session = supervisorSession {
            return await session.apps.installedApps()
        }
        let runtimeDirectory = directory.appendingPathComponent("apps/runtime", isDirectory: true)
        guard let records = try? SupervisorAppRegistry.readSnapshot(in: runtimeDirectory), !records.isEmpty else {
            return []
        }
        let appsDirectory = directory.appendingPathComponent("apps", isDirectory: true)
        if let endpoint = try? SupervisorAppsEndpoint(directory: appsDirectory) {
            return await endpoint.installedApps(from: records)
        }
        return records.map { record in
            InstalledApp(
                slug: record.slug,
                name: record.slug,
                state: InstalledApp.State(record.state),
                hasIngress: record.ingress != nil,
                sharedFolders: SupervisorSharedFolders.sharedFolders(for: record.mappings),
                usesUART: record.usesUART
            )
        }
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
            let image = try await installedImage(store: store, report: report)
            guard let imageConfig = try await image.config(for: .current).config else {
                throw RuntimeError.imageConfiguration
            }
            let snapshots = try SnapshotManager(path: directory.appendingPathComponent("snapshots"),
                                                capacityInBytes: 16 * 1024 * 1024 * 1024)
            _ = try await snapshots.unpack(image)
            try Task.checkCancellation()
            let rootPath = runs.appendingPathComponent("\(generation.uuidString).ext4")
            let environment = Self.restoreEnvironment(
                LinuxProcessConfiguration(from: imageConfig).environmentVariables,
                job: job
            )
            var environmentMap: [String: String] = [:]
            for item in environment {
                guard let separator = item.firstIndex(of: "=") else { continue }
                let key = String(item[..<separator])
                let value = String(item[item.index(after: separator)...])
                if !key.isEmpty { environmentMap[key] = value }
            }
            let runtime = ContainerGuestRuntime(
                store: store,
                snapshots: snapshots,
                kernel: kernel,
                initfs: initfs
            )
            let spec = GuestSpecification(
                identifier: "macha-\(generation.uuidString.lowercased())",
                imageReference: image.reference,
                imageDigest: image.digest,
                runsDirectory: runs,
                process: GuestProcessSpecification(
                    arguments: [],
                    environment: environmentMap,
                    hostname: "macha",
                    useInit: false,
                    stdout: .writer { data in try self.coreLog.write(data) },
                    stderr: .writer { data in try self.coreLog.write(data) }
                ),
                resources: GuestResources(
                    cpus: 4,
                    memoryBytes: 1024 * 1024 * 1024
                ),
                mounts: [.share(source: configDir.path, destination: "/config")],
                network: GuestNetworkSpecification(identifierPrefix: "macha")
            )
            let guestInstance = try await runtime.prepare(spec)
            try await guestInstance.create()
            try await guestInstance.start()
            let guest = try await guestInstance.address()
            guard let vmGateway = await (guestInstance as? ContainerGuest)?.gatewayAddress(),
                  let container = await (guestInstance as? ContainerGuest)?.linuxContainer() else {
                throw RuntimeError.missingInterface
            }
            let addresses = try localAddresses()
            active = ActiveInstance(id: spec.identifier, rootfs: rootPath, container: container,
                                    network: nil, guest: guestInstance)
            report(.progress("Starting Core"))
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
        guard let session = supervisorSession else {
            try await stop(graceful: true)
            return
        }
        let permit: UUID
        do {
            permit = try await session.jobs.beginLifecycleChange()
        } catch SupervisorJobError.busy {
            throw SupervisorLifecycleError.busy
        } catch SupervisorJobError.recoveryRequired {
            throw SupervisorLifecycleError.recoveryRequired
        }
        do {
            try await stop(graceful: true)
            try await session.stop()
            if let fence = guestFence, let boot = guestBoot {
                try fence.clear(expectedBoot: boot)
            }
            supervisorSession = nil
            guestFence = nil
            guestBoot = nil
            try await session.jobs.endLifecycleChange(permit)
        } catch {
            do { try await session.jobs.endLifecycleChange(permit) }
            catch { throw RuntimeError.cleanup("\(error.localizedDescription) Lifecycle permit cleanup failed.") }
            throw error
        }
    }

    static func restoreEnvironment(_ environment: [String], job: SupervisorJob?) -> [String] {
        guard let job else { return environment }
        return environment.filter { !$0.hasPrefix("SUPERVISOR_RESTORE_JOB_ID=") }
            + ["SUPERVISOR_RESTORE_JOB_ID=\(job.hexID)"]
    }

    private func stop(graceful: Bool) async throws {
        launchID = nil
        reportEvent = nil
        try await supervisorSession?.appRuntime.suspend()
        try await stopActive(graceful: graceful)
    }

    private func stopActive(graceful: Bool, requireSuccessfulExit: Bool = false) async throws {
        if let cleanupTask {
            try await cleanupTask.value
            return
        }
        if let cleanupFailure { throw RuntimeError.cleanup(cleanupFailure) }
        watcher?.cancel()
        watcher = nil
        portWatcher?.cancel()
        portWatcher = nil
        notificationWatcher?.cancel()
        notificationWatcher = nil
        retentionWatcher?.cancel()
        retentionWatcher = nil
        guard let instance = active else {
            await supervisorSession?.serialPortRegistry.releaseAll(for: Self.coreSerialPortOwner)
            return
        }
        active = nil
        let task = Task {
            try await Self.cleanup(instance, graceful: graceful, requireSuccessfulExit: requireSuccessfulExit)
        }
        cleanupTask = task
        do {
            try await task.value
            cleanupTask = nil
            await supervisorSession?.serialPortRegistry.releaseAll(for: Self.coreSerialPortOwner)
        } catch {
            cleanupTask = nil
            await supervisorSession?.serialPortRegistry.releaseAll(for: Self.coreSerialPortOwner)
            cleanupFailure = error.localizedDescription
            throw error
        }
    }

    private static func cleanup(
        _ original: ActiveInstance, graceful: Bool, requireSuccessfulExit: Bool = false
    ) async throws {
        let instance = original
        var failures: [String] = []
        do { try await instance.forwarder?.stop() }
        catch { failures.append("Forwarder cleanup failed: \(error.localizedDescription)") }
        instance.discoveryRelay?.unpublishLocalService()
        await instance.bluetoothProxy?.stop()
        await instance.discoveryRelay?.stop()
        if instance.created {
            if instance.started && graceful {
                do {
                    try await instance.container.kill(.term)
                    let result = try await instance.container.wait(timeoutInSeconds: requireSuccessfulExit ? 90 : 20)
                    if requireSuccessfulExit && result.exitCode != 0 {
                        failures.append("Core exited with status \(result.exitCode) during initialization.")
                    }
                } catch {
                    if requireSuccessfulExit {
                        failures.append("Graceful Core shutdown failed: \(error.localizedDescription)")
                    } else {
                        UnifiedLogging.supervisor.warning("graceful Core shutdown timed out; forcing stop: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
            if let guest = instance.guest {
                do { try await guest.stop(graceful: false) }
                catch { failures.append("Guest cleanup failed: \(error.localizedDescription)") }
            } else {
                do { try await instance.container.stop() }
                catch { failures.append("VM cleanup failed: \(error.localizedDescription)") }
            }
        }
        if instance.guest == nil, let networkValue = instance.network {
            var network = networkValue
            do { try network.releaseInterface(instance.id) }
            catch { failures.append("Network cleanup failed: \(error.localizedDescription)") }
            if failures.isEmpty {
                do { try FileManager.default.removeItem(at: instance.rootfs) }
                catch { failures.append("Temporary filesystem cleanup failed: \(error.localizedDescription)") }
            }
        }
        if !failures.isEmpty { throw RuntimeError.cleanup(failures.joined(separator: " ")) }
    }

    func installedImage(
        store: ImageStore, reference: String = MachaRuntime.imageReference,
        report: @escaping @Sendable (RuntimeEvent) -> Void
    ) async throws -> Image {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("installed-image.plist"))
        if let image = try await store.getOrNil(reference: reference) {
            report(.progress("Preparing Home Assistant Core"))
            return image
        }
        let image = try await pullImage(store: store, reference: reference, report: report)
        report(.progress("Preparing Home Assistant Core"))
        return image
    }

    private func pullImage(
        store: ImageStore, reference: String,
        report: @escaping @Sendable (RuntimeEvent) -> Void
    ) async throws -> Image {
        let message = "Downloading Home Assistant Core"
        report(.downloadProgress(message, 0))
        let tracker = DownloadProgressTracker(message: message, report: report)
        return try await store.pull(reference: reference, platform: .current) { events in
            await tracker.record(events)
        }
    }

    private func configuredPorts() throws -> [UInt16]? {
        let file = try SupervisorConfigurationLayout.configuration(directory: directory)
            .appendingPathComponent(".storage/http")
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
        let forwarder = PortForwarder(addresses: addresses, port: NWEndpoint.Port(rawValue: hostPortOverride ?? port)!)
        active?.forwarder = forwarder
        try await forwarder.start(guest: guest, guestPort: NWEndpoint.Port(rawValue: port)) { [weak self] message in
            Task { await self?.forwarderFailed(generation, message: message) }
        }
        try checkStartup(generation)
    }

    private func endpointSelection(addresses: [String], vmGateway: String, port: UInt16,
                                   generation: UUID) async throws -> CoreEndpoints.Selection {
        if let hostPortOverride {
            try checkStartup(generation)
            return .init(listenerAddresses: ["127.0.0.1"], urls: ["http://127.0.0.1:\(hostPortOverride)"])
        }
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
        let url = URL(string: "http://127.0.0.1:\(hostPortOverride ?? port)/")!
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
