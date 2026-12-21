import Containerization
import Foundation

struct SupervisorBackupService: Sendable {
    struct Limits: Sendable {
        let archiveBytes: UInt64
        let expandedBytes: Int64
        let entries: Int
    }

    let router: SupervisorRouter
    private let jobs: SupervisorJobs
    private let storage: SupervisorBackupStorage
    private let backups: SupervisorBackupCoordinator
    private let restores: SupervisorRestoreCoordinator
    private let importer: SupervisorBackupImporter
    private let apps: SupervisorAppsEndpoint

    init(
        jobs: SupervisorJobs, storage: SupervisorBackupStorage, log: SupervisorLog,
        coreLog: SupervisorLog? = nil,
        status: SupervisorStatusEndpoint, apps: SupervisorAppsEndpoint, ingress: SupervisorIngress,
        auth: SupervisorAuthEndpoint? = nil,
        services: SupervisorServicesEndpoint? = nil,
        discovery: SupervisorDiscoveryEndpoint? = nil,
        resolution: SupervisorResolutionEndpoint? = nil,
        security: SupervisorSecurityEndpoint? = nil,
        time: SupervisorTimeEndpoint? = nil,
        host: SupervisorHostEndpoint? = nil,
        network: SupervisorNetworkEndpoint? = nil,
        hardware: SupervisorHardwareEndpoint? = nil,
        platformPlugins: SupervisorPlatformPluginsEndpoint? = nil,
        mounts: SupervisorMountsEndpoint? = nil,
        core: @escaping @Sendable () async throws -> LinuxContainer,
        coreSocket: URL,
        image: Image, directory: URL, config: URL, limits: Limits,
        notify: @escaping @Sendable (SupervisorJob) async throws -> Void,
        checkCore: @escaping SupervisorHTTPTransport.Handler,
        restartRunningCore: @escaping @Sendable (Bool) async throws -> Void,
        startCore: (@Sendable () async throws -> Void)? = nil,
        stopRunningCore: (@Sendable () async throws -> Void)? = nil,
        updateCore: (@Sendable (String?, Bool) async throws -> Void)? = nil,
        coreStats: (@Sendable () async throws -> SupervisorAppStats)? = nil,
        coreSockets: (@Sendable () async throws -> [CoreSocketInfo])? = nil,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalizeRestore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restoreNeedsAttention: @escaping SupervisorRestoreCoordinator.Attention
    ) {
        let backups = SupervisorBackupCoordinator(jobs: jobs, notify: notify)
        let restores = SupervisorRestoreCoordinator(jobs: jobs, attention: restoreNeedsAttention, notify: notify)
        let ssl = directory.appendingPathComponent("ssl", isDirectory: true)
        let importer = SupervisorBackupImporter(jobs: jobs, storage: storage, maxArchiveBytes: limits.archiveBytes)
        let remover = SupervisorBackupRemover(jobs: jobs, storage: storage)
        let freezeController = SupervisorBackupFreezeController(
            jobs: jobs,
            freezeCore: {
                _ = try await core()
                _ = try await CoreSupervisorControl.run(
                    socket: coreSocket,
                    request: Data(#"{"operation":"start"}"#.utf8)
                )
            },
            thawCore: {
                _ = try await CoreSupervisorControl.run(
                    socket: coreSocket,
                    request: Data(#"{"operation":"end"}"#.utf8)
                )
            }
        )
        router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: log), jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage), status: status, apps: apps, ingress: ingress,
            auth: auth, services: services, discovery: discovery, resolution: resolution, security: security,
            time: time, host: host, network: network, hardware: hardware, platformPlugins: platformPlugins,
            coreCheck: SupervisorCoreCheckEndpoint(
                check: checkCore,
                report: { message in
                    do { try log.record(message) } catch {
                        UnifiedLogging.supervisor.error("unable to write Core check log")
                    }
                }),
            coreRestart: SupervisorCoreRestartEndpoint(
                checkState: checkCore, restart: restartRunningCore,
                report: { message in
                    do { try log.record(message) } catch {
                        UnifiedLogging.supervisor.error("unable to write Core restart log")
                    }
                }),
            coreControl: SupervisorCoreControlEndpoint(
                checkState: checkCore,
                start: startCore ?? { throw SupervisorCoreControlError.alreadyRunning },
                stop: stopRunningCore ?? { throw SupervisorCoreControlError.notRunning },
                rebuild: restartRunningCore,
                update: updateCore,
                stats: coreStats ?? { .zero },
                sockets: coreSockets ?? { [] },
                report: { message in
                    do { try log.record(message) } catch {
                        UnifiedLogging.supervisor.error("unable to write Core control log")
                    }
                }
            ),
            coreLogs: coreLog.map { SupervisorLogEndpoint(log: $0) },
            listings: SupervisorBackupListingEndpoint(storage: storage),
            createBackup: SupervisorBackupCreateEndpoint { options in
                let coreVersion = await status.currentCoreVersion()
                return try await backups.startBackup(
                    options: options, storage: storage, core: core, coreSocket: coreSocket,
                    image: image, config: config, ssl: ssl, directory: directory,
                    apps: apps, coreVersion: coreVersion,
                    maxEntries: limits.entries, maxBytes: limits.expandedBytes,
                    maxArchiveBytes: limits.archiveBytes
                )
            },
            restoreBackup: SupervisorBackupRestoreEndpoint { slug, options in
                let coreVersion = await status.currentCoreVersion()
                return try await restores.startRestore(
                    slug: slug, options: options, storage: storage, directory: directory,
                    image: image, currentCoreVersion: coreVersion,
                    maxEntries: limits.entries, maxBytes: limits.expandedBytes,
                    maxArchiveBytes: limits.archiveBytes,
                    apps: apps,
                    stopCore: stopCore, restartCore: restartCore, finalize: finalizeRestore
                )
            },
            uploadBackup: SupervisorBackupUploadEndpoint { upload, locations, filename in
                try await importer.importBackup(upload, locations: locations, filename: filename)
            },
            deleteBackup: SupervisorBackupDeleteEndpoint { slug, locations in
                try await remover.remove(slug: slug, locations: locations)
            },
            backupLifecycle: SupervisorBackupLifecycleEndpoint(storage: storage, freeze: freezeController),
            mounts: mounts
        )
        apps.setPreUpdateBackup { [weak apps] slug, version in
            guard let apps else { return }
            let backupSlug = String(UUID().uuidString.lowercased().prefix(8))
            let snapshot = try await apps.backupSnapshot(
                requestedSlugs: [slug], includeAllInstalled: false, directory: directory
            )
            let options = SupervisorBackupRequest(
                type: .partial, name: "addon_\(slug)_\(version)",
                password: nil, compressed: true,
                includeHomeAssistant: false, includeDatabase: false,
                folders: [], addons: [slug], background: false,
                locations: [.local], extra: [:], filename: nil
            )
            let archiveAddons = snapshot.descriptors.map {
                SupervisorBackupRequest.ArchiveAddon(slug: $0.slug, name: $0.name, version: $0.version)
            }
            let archiveRequest = try options.archiveInput(
                slug: backupSlug, date: Date(),
                resolvedAddons: archiveAddons,
                repositories: snapshot.repositories
            )
            let workspaceID = UUID()
            let workspace = try await storage.createWorkspace(job: workspaceID, slug: backupSlug, location: .local)
            let output = workspace.appendingPathComponent("output", isDirectory: true)
            let addonStageRoot = workspace.appendingPathComponent("addons-stage", isDirectory: true)
            let stoppedApps = try await apps.stopAppsForBackup([slug])
            do {
                try FileManager.default.createDirectory(
                    at: addonStageRoot, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let staged = try snapshot.descriptors.map {
                    try SupervisorAppBackup.stage($0, into: addonStageRoot)
                }
                defer { try? FileManager.default.removeItem(at: addonStageRoot) }
                try await BackupArchiveCreator.createWithTimeout(
                    workspace: output, source: config, ssl: nil, folders: [:],
                    addons: staged, request: archiveRequest, maximumBytes: limits.archiveBytes
                )
                let inspection = try SupervisorBackupMetadataInspector.inspect(
                    workspace: output, maxArchiveBytes: limits.archiveBytes
                )
                _ = try await BackupArchiveValidator.validateWithTimeout(
                    workspace: output, seal: inspection.seal, password: nil,
                    maxEntries: limits.entries, maxBytes: limits.expandedBytes
                )
                try await storage.publishInspected(
                    job: workspaceID, provisional: backupSlug, location: .local,
                    inspection: inspection, maxArchiveBytes: limits.archiveBytes
                )
            } catch {
                try? await storage.discardWorkspaceIfPresent(job: workspaceID)
                if !stoppedApps.isEmpty {
                    await apps.restartAppsAfterBackup(stoppedApps)
                }
                throw error
            }
        }
        self.jobs = jobs
        self.storage = storage
        self.backups = backups
        self.restores = restores
        self.importer = importer
        self.apps = apps
    }

    // The caller must independently verify that Core and all helper guests
    // have stopped before invoking recovery.
    func reconcileAfterGuestsStopped(directory: URL) async throws -> SupervisorRestoreRecovery.Outcome {
        let journal = SupervisorRestoreJournal(directory: directory)
        let state = try journal.inspect()
        let interrupted = try await jobs.interrupted()
        if state != .none || interrupted?.kind == .restore {
            let outcome = try await SupervisorRestoreRecovery.reconcile(
                journal: journal, jobs: jobs, verifyStopped: {}
            )
            if outcome == .ready, let interrupted, interrupted.kind == .restore {
                try await storage.discardWorkspaceIfPresent(job: interrupted.id)
            }
            return outcome
        }
        guard let interrupted else { return .ready }
        switch interrupted.kind {
        case .backup:
            try await backups.recoverInterrupted(storage: storage, guestsStopped: true)
        case .importBackup:
            try await importer.recoverInterrupted(guestsStopped: true)
        case .deleteBackup:
            _ = try await jobs.failAfterRecovery(
                interrupted.id, message: "Backup deletion was interrupted; check the remaining backups and retry."
            )
        case .restore:
            throw SupervisorJobError.invalidTransition
        case .coreUpdate:
            _ = try await jobs.failAfterRecovery(
                interrupted.id, message: "The Core update was interrupted; check Core status and retry."
            )
        case .appInstall, .appUpdate, .appRebuild, .appRemove, .appStart, .appStop, .appRestart, .appOptions:
            _ = try await jobs.failAfterRecovery(
                interrupted.id, message: "The app operation was interrupted; check its state and retry."
            )
        }
        return .ready
    }

    func finishResumedRestore(_ job: SupervisorJob, directory: URL) async throws {
        let completed = try await jobs.succeedRestoreAfterRecoveryForFinalization(job.id)
        do {
            try SupervisorRestoreJournal(directory: directory).finalize(job: completed)
            try await storage.discardWorkspaceIfPresent(job: job.id)
            try await jobs.completeRestoreFinalization(job.id)
        } catch {
            try await jobs.requireFinalizationRecovery(job.id)
            throw error
        }
    }

    func retryNotifications() async throws {
        try await backups.retryNotifications()
        try await restores.retryNotifications()
        try await apps.retryJobNotifications()
    }

    func detachApps() async {
        await apps.detach()
    }
}
