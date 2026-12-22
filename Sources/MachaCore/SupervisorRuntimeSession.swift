import Containerization
import Darwin
import Foundation

struct SupervisorPanelNotificationError: LocalizedError {
    var errorDescription: String? { "Home Assistant could not synchronize the app panel." }
}

// Owns the listener and service independently of the Core VM, so a restore
// can restart Core without interrupting the Supervisor job that requested it.
actor SupervisorRuntimeSession {
    let jobs: SupervisorJobs
    let storage: SupervisorBackupStorage
    let status: SupervisorStatusEndpoint
    let service: SupervisorBackupService
    let apps: SupervisorAppsEndpoint
    let appRuntime: SupervisorAppRuntime
    let mounts: SupervisorMountsEndpoint
    let resolution: SupervisorResolutionEndpoint
    let serialPortRegistry: SerialPortRegistry
    let store: ImageStore
    let socket: URL
    let coreSocket: URL
    private(set) var image: Image
    let snapshots: SnapshotManager
    let kernel: Kernel
    let initfs: Mount
    private let dataDirectory: URL
    private let socketDirectory: URL
    private let transport: SupervisorHTTPTransport
    private let coreProxy: SupervisorCoreAPIProxy
    private let ingress: SupervisorIngress
    private let networkObserver: MacOSNetworkChangeObserver?
    private var stopped = false

    private init(
        jobs: SupervisorJobs, storage: SupervisorBackupStorage, status: SupervisorStatusEndpoint,
        service: SupervisorBackupService, apps: SupervisorAppsEndpoint, appRuntime: SupervisorAppRuntime,
        mounts: SupervisorMountsEndpoint, resolution: SupervisorResolutionEndpoint,
        serialPortRegistry: SerialPortRegistry,
        store: ImageStore, image: Image, snapshots: SnapshotManager,
        kernel: Kernel, initfs: Mount, dataDirectory: URL, socketDirectory: URL,
        transport: SupervisorHTTPTransport, coreProxy: SupervisorCoreAPIProxy,
        ingress: SupervisorIngress, networkObserver: MacOSNetworkChangeObserver?
    ) {
        self.jobs = jobs
        self.storage = storage
        self.status = status
        self.service = service
        self.apps = apps
        self.appRuntime = appRuntime
        self.mounts = mounts
        self.resolution = resolution
        self.serialPortRegistry = serialPortRegistry
        self.store = store
        self.image = image
        self.snapshots = snapshots
        self.kernel = kernel
        self.initfs = initfs
        self.dataDirectory = dataDirectory
        self.socketDirectory = socketDirectory
        socket = socketDirectory.appendingPathComponent("supervisor.sock")
        coreSocket = socketDirectory.appendingPathComponent("core.sock")
        self.transport = transport
        self.coreProxy = coreProxy
        self.ingress = ingress
        self.networkObserver = networkObserver
    }

    func updateImage(_ newImage: Image) {
        image = newImage
    }

    static func start(
        directory: URL, jobs: SupervisorJobs, storage: SupervisorBackupStorage,
        log: SupervisorLog, coreLog: SupervisorLog? = nil, status: SupervisorStatusEndpoint,
        apps: SupervisorAppsEndpoint,
        logMaxBytes: UInt64 = 1_048_576, logGenerations: Int = 3,
        sharedFolderOrigins: (@Sendable () async -> SharedFolderOrigins)? = nil,
        serialPortConfigurations: (@Sendable () async -> [SerialPortConfiguration])? = nil,
        isHostPowerControlEnabled: @escaping @Sendable () async -> Bool = { false },
        performHostPowerAction: (@Sendable (HostPowerAction) async throws -> Void)? = nil,
        core: @escaping @Sendable () async throws -> LinuxContainer,
        store: ImageStore, image: Image, snapshots: SnapshotManager, kernel: Kernel, initfs: Mount,
        limits: SupervisorBackupService.Limits, output: any Writer, errors: any Writer,
        notify: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restartRunningCore: @escaping @Sendable (Bool) async throws -> Void,
        startCore: (@Sendable () async throws -> Void)? = nil,
        stopRunningCore: (@Sendable () async throws -> Void)? = nil,
        updateCore: (@Sendable (String?, Bool) async throws -> Void)? = nil,
        coreStats: (@Sendable () async throws -> SupervisorAppStats)? = nil,
        coreSockets: (@Sendable () async throws -> [CoreSocketInfo])? = nil,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalizeRestore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restoreNeedsAttention: @escaping SupervisorRestoreCoordinator.Attention,
        onAppsChange: (@Sendable ([InstalledApp]) -> Void)? = nil,
        onCoreRestartRequired: (@Sendable (Bool) -> Void)? = nil
    ) async throws -> SupervisorRuntimeSession {
        guard let maximumArchiveBytes = Int64(exactly: limits.archiveBytes), maximumArchiveBytes > 0 else {
            throw SupervisorHTTPTransportError.invalidAddress
        }
        let configuration = try SupervisorConfigurationLayout.configuration(directory: directory)
        let uploads = directory.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(
            at: uploads, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var template = Array("/tmp/macha-sv-XXXXXXXX".utf8CString)
        guard let path = mkdtemp(&template) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let socketDirectory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let coreSocket = socketDirectory.appendingPathComponent("core.sock")
        let coreProxy = SupervisorCoreAPIProxy(socket: coreSocket)
        let ingress = SupervisorIngress { id in
            try await SupervisorIngressUserLookup.resolve(id, core: core, socket: coreSocket)
        }
        let auth = SupervisorAuthEndpoint(
            directory: directory,
            coreRequest: { await coreProxy.response(to: $0) },
            listUsers: {
                _ = try await core()
                let request = try JSONSerialization.data(withJSONObject: ["operation": "auth_list"])
                let output = try await CoreSupervisorControl.run(
                    socket: coreSocket, request: request
                )
                struct Payload: Decodable { let users: [SupervisorAuthEndpoint.User] }
                return try JSONDecoder().decode(Payload.self, from: output).users
            }
        )
        var networkObserver: MacOSNetworkChangeObserver?
        do {
            let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("apps/runtime")) { _ in
                guard let onAppsChange else { return }
                Task {
                    onAppsChange(await apps.installedApps())
                }
            }
            let services = SupervisorServicesEndpoint(
                directory: directory,
                installedApps: { try await registry.all() }
            )
            let discovery = SupervisorDiscoveryEndpoint(
                directory: directory,
                installedApps: { try await registry.all() },
                coreRequest: { await coreProxy.response(to: $0) }
            )
            let resolution = SupervisorResolutionEndpoint(
                directory: directory,
                onIssueEvent: { payload in
                    Task {
                        _ = try? await CoreSupervisorControl.run(socket: coreSocket, request: payload)
                    }
                }
            )
            let security = SupervisorSecurityEndpoint(directory: directory)
            let time = SupervisorTimeEndpoint(status: status)
            let mounts = try SupervisorMountsEndpoint(
                directory: directory,
                sharedFolderOrigins: sharedFolderOrigins
            )
            let host = SupervisorHostEndpoint(
                logs: SupervisorLogEndpoint(log: HostSystemLog()),
                directory: directory,
                sharedFolderOrigins: sharedFolderOrigins,
                mounts: mounts,
                claimedDiskUUIDs: { await mounts.claimedDiskUUIDs() },
                isPowerControlEnabled: isHostPowerControlEnabled,
                performPowerAction: performHostPowerAction
            )
            let network = SupervisorNetworkEndpoint(status: status)
            networkObserver = MacOSNetworkChangeObserver {
                Task { await network.invalidateCache() }
            }
            let hardware = SupervisorHardwareEndpoint()
            let platformPlugins = SupervisorPlatformPluginsEndpoint()
            await storage.attachMounts(mounts)
            let service = SupervisorBackupService(
                jobs: jobs, storage: storage, log: log, coreLog: coreLog, status: status, apps: apps, ingress: ingress,
                auth: auth, services: services, discovery: discovery, resolution: resolution, security: security,
                time: time, host: host, network: network, hardware: hardware, platformPlugins: platformPlugins,
                mounts: mounts, core: core,
                coreSocket: coreSocket,
                image: image, directory: directory, config: configuration,
                limits: limits, notify: notify,
                checkCore: { await coreProxy.response(to: $0) },
                restartRunningCore: restartRunningCore,
                startCore: startCore,
                stopRunningCore: stopRunningCore,
                updateCore: updateCore,
                coreStats: coreStats,
                coreSockets: coreSockets,
                stopCore: stopCore, restartCore: restartCore, finalizeRestore: finalizeRestore,
                restoreNeedsAttention: restoreNeedsAttention
            )
            let appData = try SupervisorAppData(directory: directory.appendingPathComponent("apps/data"))
            let appLogs = try SupervisorAppLogs(
                directory: directory.appendingPathComponent("logs"),
                maxBytes: logMaxBytes, generations: logGenerations)
            let appJobs = SupervisorAppJobs(
                jobs: jobs, notify: notify,
                report: { message in
                    do { try log.record(message) } catch {
                        UnifiedLogging.supervisor.error("unable to write app job log")
                    }
                })
            let serialPortRegistry = SerialPortRegistry()
            let factory = SupervisorAppVMFactory(
                store: store, snapshots: snapshots, kernel: kernel, initfs: initfs,
                runs: directory.appendingPathComponent("runs"), output: output, errors: errors, appLogs: appLogs,
                sharedDirectory: directory,
                sharedFolderOrigins: sharedFolderOrigins,
                activeSharedMounts: { usage in await mounts.activeSharedMounts(for: usage) },
                serialPortConfigurations: serialPortConfigurations,
                serialPortRegistry: serialPortRegistry,
                timezone: { await status.currentTimezone },
                coreVersion: { await status.currentCoreVersion() },
                handler: { request in await service.router.response(to: request) },
                coreHandler: { request in await coreProxy.response(to: request) },
                coreSocket: socketDirectory.appendingPathComponent("core.sock"),
                authHandler: { request, slug in await auth.authenticate(request: request, appSlug: slug) },
                servicesHandler: { request, slug in
                    let (stripped, version) = SupervisorAppGateway.stripVersion(request)
                    return await services.response(to: stripped, appSlug: slug, version: version)
                },
                discoveryHandler: { request, slug in
                    let (stripped, version) = SupervisorAppGateway.stripVersion(request)
                    return await discovery.response(to: stripped, appSlug: slug, version: version)
                },
                selfInfo: { record, version in
                    do {
                        guard let current = try await registry.get(record.slug) else {
                            return .error(404, "App not found")
                        }
                        return await apps.selfInfo(for: current, version: version)
                    } catch {
                        UnifiedLogging.supervisor.error("unable to read app state")
                        return .error(500, "Unable to load app information")
                    }
                },
                selfOptions: { record in
                    do {
                        guard let current = try await registry.get(record.slug) else {
                            return .error(404, "App not found")
                        }
                        return await apps.selfOptions(for: current)
                    } catch {
                        UnifiedLogging.supervisor.error("unable to read app state")
                        return .error(500, "Unable to load app configuration")
                    }
                },
                report: { message in
                    do { try log.record(message) } catch {
                        UnifiedLogging.supervisor.error("unable to write app networking warning")
                    }
                },
                onImagePullProgress: { progress in
                    Task {
                        _ = await jobs.updateActiveProgress(
                            Int((min(max(progress, 0), 1) * 100).rounded()),
                            stage: "downloading")
                    }
                }
            )
            let appRuntime = SupervisorAppRuntime(
                registry: registry, data: appData,
                launch: { record, data in
                    try await factory.launch(record, data: data)
                },
                resolve: { definition in
                    try await factory.resolve(definition)
                },
                report: { message in
                    do { try log.record(message) } catch {
                        UnifiedLogging.supervisor.error("unable to write app runtime warning")
                    }
                },
                onAppStarted: { [weak resolution, weak apps] slug in
                    await resolution?.clearAppRestartRequired(slug: slug)
                    if let onAppsChange, let apps {
                        onAppsChange(await apps.installedApps())
                    }
                }
            )
            await mounts.setOnSharedMountChange { [weak resolution, weak apps] usages in
                let affectedFolders: Set<SharedFolder> = Set(
                    usages.compactMap { usage in
                        switch usage {
                        case .media: .media
                        case .share: .share
                        case .backup: nil
                        }
                    })
                guard !affectedFolders.isEmpty else { return }
                let runningApps = (try? await registry.all()) ?? []
                let affectedSlugs = Set(
                    runningApps.compactMap { record -> String? in
                        guard record.state == .running else { return nil }
                        let folders = SupervisorSharedFolders.sharedFolders(for: record.mappings)
                        return folders.isDisjoint(with: affectedFolders) ? nil : record.slug
                    })
                await resolution?.markRestartRequired(core: true, appSlugs: affectedSlugs)
                onCoreRestartRequired?(true)
                if let onAppsChange, let apps {
                    onAppsChange(await apps.installedApps())
                }
            }
            await resolution.setApplySuggestionHandler { [weak resolution, weak appRuntime, weak apps] suggestion in
                guard suggestion.type == "execute_rebuild", suggestion.context == "system",
                    let resolution, let appRuntime
                else { return }
                let pendingSlugs = await resolution.pendingRestartAppSlugs()
                let coreNeedsRestart = await resolution.isCoreRestartRequired()
                for slug in pendingSlugs.sorted() {
                    if let record = try? await registry.get(slug), record.state == .running {
                        try await appRuntime.restart(slug)
                    } else {
                        await resolution.clearAppRestartRequired(slug: slug)
                    }
                }
                if coreNeedsRestart {
                    try await restartRunningCore(false)
                }
                onCoreRestartRequired?(false)
                if let onAppsChange, let apps {
                    onAppsChange(await apps.installedApps())
                }
            }
            await ingress.attach(appRuntime)
            await apps.attach(
                runtime: appRuntime, jobs: appJobs, logs: appLogs, ingress: ingress,
                sharedDirectory: directory,
                isPwnedEnabled: { await security.isPwnedEnabled() },
                pendingRestartAppSlugs: { await resolution.pendingRestartAppSlugs() },
                notifyPanel: { slug, enabled in
                    let request = SupervisorHTTPRequest(
                        method: enabled ? "POST" : "DELETE",
                        target: "/api/hassio_push/panel/\(slug)", range: nil,
                        body: Data())
                    let response = await coreProxy.response(to: request)
                    guard (200..<300).contains(response.status) else { throw SupervisorPanelNotificationError() }
                },
                report: { message in
                    do { try log.record(message) } catch {
                        UnifiedLogging.supervisor.error("unable to write app metadata warning")
                    }
                })
            let transport = try await SupervisorHTTPTransport.startPrivateSocket(
                directory: socketDirectory,
                uploads: .init(directory: uploads, maximumArchiveBytes: maximumArchiveBytes),
                ingress: ingress
            ) { request in
                await service.router.response(to: request)
            }
            let supervisorSocket = socketDirectory.appendingPathComponent("supervisor.sock")
            do {
                try SupervisorCLISocket.publish(socket: supervisorSocket, in: directory)
            } catch {
                UnifiedLogging.supervisor.warning("unable to publish CLI socket pointer: \(error.localizedDescription)")
            }
            return SupervisorRuntimeSession(
                jobs: jobs, storage: storage, status: status, service: service,
                apps: apps, appRuntime: appRuntime,
                mounts: mounts, resolution: resolution,
                serialPortRegistry: serialPortRegistry,
                store: store,
                image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
                dataDirectory: directory, socketDirectory: socketDirectory, transport: transport, coreProxy: coreProxy,
                ingress: ingress, networkObserver: networkObserver)
        } catch {
            SupervisorCLISocket.clear(in: directory)
            networkObserver?.stop()
            await jobs.closeStorage()
            let original = error
            do {
                try await coreProxy.stop()
                try removeSocketDirectory(socketDirectory)
            } catch {
                throw RuntimeError.cleanup(
                    "\(original.localizedDescription) Socket cleanup failed: \(error.localizedDescription)")
            }
            throw original
        }
    }

    func stop() async throws {
        guard !stopped else { return }
        SupervisorCLISocket.clear(in: dataDirectory)
        networkObserver?.stop()
        await mounts.setOnSharedMountChange(nil)
        await resolution.setApplySuggestionHandler(nil)
        await resolution.setOnIssueEvent(nil)
        try await appRuntime.suspend()
        try await coreProxy.stop()
        try await transport.stop()
        await service.detachApps()
        await ingress.detach()
        try Self.removeSocketDirectory(socketDirectory)
        await jobs.closeStorage()
        stopped = true
    }

    private static func removeSocketDirectory(_ directory: URL) throws {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw SupervisorHTTPTransportError.invalidSocketDirectory
        }
        for name in ["supervisor.sock", "core.sock"] {
            var socket = stat()
            if fstatat(root, name, &socket, AT_SYMLINK_NOFOLLOW) == 0 {
                guard socket.st_mode & S_IFMT == S_IFSOCK, socket.st_uid == getuid() else {
                    throw SupervisorHTTPTransportError.invalidSocketDirectory
                }
                guard unlinkat(root, name, 0) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else if errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        guard rmdir(directory.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
