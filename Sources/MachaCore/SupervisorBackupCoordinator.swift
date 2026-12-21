import Containerization
import Foundation

actor SupervisorBackupCoordinator {
    typealias Backup = @Sendable (SupervisorJob) async throws -> String
    typealias Notify = @Sendable (SupervisorJob) async throws -> Void
    typealias CleanFailure = @Sendable (SupervisorJob, any Error) async throws -> Void

    private let jobs: SupervisorJobs
    private let notify: Notify
    private var notificationsInFlight: Set<UUID> = []

    init(jobs: SupervisorJobs, notify: @escaping Notify) {
        self.jobs = jobs
        self.notify = notify
    }

    // The operation must create and publish the archive before returning its
    // slug. Any error leaves the durable job pending for reconciliation.
    func startBackup(
        _ operation: @escaping Backup,
        background: Bool = true,
        cleanFailure: @escaping CleanFailure = { _, error in throw error }
    ) async throws -> SupervisorJob {
        let job = try await jobs.start(.backup)
        if background {
            Task { await execute(job, operation: operation, cleanFailure: cleanFailure) }
            return job
        }
        await execute(job, operation: operation, cleanFailure: cleanFailure)
        return try await jobs.get(job.id) ?? job
    }

    // The caller must serialize Core lifecycle changes with the backup and
    // retain the supplied runtime resources until the job is reconciled.
    func startBackup(
        options: SupervisorBackupRequest, storage: SupervisorBackupStorage,
        core: @escaping @Sendable () async throws -> LinuxContainer,
        coreSocket: URL,
        image: Image, config: URL, ssl: URL? = nil, directory: URL? = nil,
        apps: SupervisorAppsEndpoint? = nil,
        coreVersion: String = CoreVersion.minimumSupportedString,
        maxEntries: Int, maxBytes: Int64, maxArchiveBytes: UInt64
    ) async throws -> SupervisorJob {
        let slug = String(UUID().uuidString.lowercased().prefix(8))
        let validationRequest = try SupervisorRestorePipeline.validationInput(
            password: options.password, maxEntries: maxEntries, maxBytes: maxBytes
        )
        var folders: [SupervisorBackupFolder: URL] = [:]
        if let directory {
            for folder in options.folders {
                folders[folder] = try folder.ensureDirectory(in: directory)
            }
        } else if let ssl, options.folders.contains(.ssl) {
            folders[.ssl] = ssl
        }
        let includeAllInstalled = options.type == .full || options.includeAllAddons
        let snapshot: SupervisorAppsEndpoint.BackupSnapshot
        if let apps, let directory, includeAllInstalled || !options.addons.isEmpty {
            snapshot = try await apps.backupSnapshot(
                requestedSlugs: includeAllInstalled ? nil : options.addons,
                includeAllInstalled: includeAllInstalled,
                directory: directory
            )
        } else {
            snapshot = SupervisorAppsEndpoint.BackupSnapshot(descriptors: [], repositories: [])
        }
        let archiveAddons = snapshot.descriptors.map {
            SupervisorBackupRequest.ArchiveAddon(slug: $0.slug, name: $0.name, version: $0.version)
        }
        let archiveRequest = try options.archiveInput(
            slug: slug, date: Date(),
            resolvedAddons: archiveAddons,
            repositories: snapshot.repositories
        )
        let targetLocations: [SupervisorBackupLocation]
        if options.locationExplicit {
            targetLocations = options.locations
        } else {
            targetLocations = [await storage.defaultBackupLocation()]
        }
        return try await startBackup(
            slug: slug, storage: storage,
            location: targetLocations[0],
            additionalLocations: Array(targetLocations.dropFirst()),
            background: options.background,
            core: core, coreSocket: coreSocket,
            image: image, config: config, ssl: ssl, folders: folders,
            addonDescriptors: snapshot.descriptors, apps: apps,
            includeHomeAssistant: options.includeHomeAssistant,
            coreVersion: coreVersion,
            archiveRequest: archiveRequest,
            validationRequest: validationRequest, maxArchiveBytes: maxArchiveBytes
        )
    }

    func startBackup(
        slug: String, storage: SupervisorBackupStorage, location: SupervisorBackupLocation = .local,
        additionalLocations: [SupervisorBackupLocation] = [],
        background: Bool = true,
        core: @escaping @Sendable () async throws -> LinuxContainer,
        coreSocket: URL,
        image: Image, config: URL, ssl: URL? = nil,
        folders: [SupervisorBackupFolder: URL] = [:],
        addonDescriptors: [SupervisorAppBackup.Descriptor] = [],
        apps: SupervisorAppsEndpoint? = nil,
        includeHomeAssistant: Bool = true,
        coreVersion: String = CoreVersion.minimumSupportedString,
        archiveRequest: Data,
        validationRequest: Data, maxArchiveBytes: UInt64
    ) async throws -> SupervisorJob {
        try await startBackup(
            { job in
                if includeHomeAssistant {
                    _ = try await core()
                }
                let workspace = try await storage.createWorkspace(job: job.id, slug: slug, location: location)
                let stoppedApps: [String]
                if let apps, !addonDescriptors.isEmpty {
                    stoppedApps = try await apps.stopAppsForBackup(addonDescriptors.map(\.slug))
                } else {
                    stoppedApps = []
                }
                let addonStageRoot = workspace.appendingPathComponent("addons-stage", isDirectory: true)
                do {
                    _ = await self.jobs.updateProgress(job.id, progress: 15, stage: "staging")
                    var stagedAddons: [SupervisorAppBackup.StagedApp] = []
                    if !addonDescriptors.isEmpty {
                        try FileManager.default.createDirectory(
                            at: addonStageRoot, withIntermediateDirectories: true,
                            attributes: [.posixPermissions: 0o700]
                        )
                        for descriptor in addonDescriptors {
                            stagedAddons.append(try SupervisorAppBackup.stage(descriptor, into: addonStageRoot))
                        }
                    }
                    defer { try? FileManager.default.removeItem(at: addonStageRoot) }
                    _ = await self.jobs.updateProgress(job.id, progress: 40, stage: "archiving")
                    try await SupervisorBackupPipeline.create(
                        job: job, slug: slug, storage: storage, location: location, coreSocket: coreSocket,
                        image: image,
                        config: config, ssl: ssl, folders: folders, addons: stagedAddons,
                        includeHomeAssistant: includeHomeAssistant,
                        coreVersion: coreVersion,
                        archiveRequest: archiveRequest,
                        validationRequest: validationRequest, maxArchiveBytes: maxArchiveBytes
                    )
                    if !additionalLocations.isEmpty {
                        _ = await self.jobs.updateProgress(job.id, progress: 85, stage: "copying")
                        try await storage.copyBackup(
                            slug: slug, from: location, to: additionalLocations,
                            maxArchiveBytes: maxArchiveBytes
                        )
                    }
                } catch {
                    if let apps, !stoppedApps.isEmpty {
                        await apps.restartAppsAfterBackup(stoppedApps)
                    }
                    throw error
                }
                if let apps, !stoppedApps.isEmpty {
                    await apps.restartAppsAfterBackup(stoppedApps)
                }
                return slug
            }, background: background,
            cleanFailure: { job, error in
                try await Self.cleanFailedBackup(job: job, error: error, storage: storage)
            })
    }

    static func cleanFailedBackup(
        job: SupervisorJob, error: any Error,
        storage: SupervisorBackupStorage
    ) async throws {
        if error is SupervisorBackupHookFailure { throw error }
        if case BackupArchiveCreator.Error.cleanup = error { throw error }
        if case SupervisorBackupStorageError.uncertainPublication = error { throw error }
        try await storage.discardWorkspaceIfPresent(job: job.id)
    }

    // Core and all helper guests must be stopped before reconciling hooks and
    // deciding whether an interrupted archive was published.
    func recoverInterrupted(storage: SupervisorBackupStorage, guestsStopped: Bool) async throws {
        guard let job = try await jobs.interrupted(), job.kind == .backup else {
            throw SupervisorJobError.invalidTransition
        }
        guard guestsStopped else { throw SupervisorJobError.recoveryRequired }
        switch try await storage.recoverIfPresent(job: job.id) {
        case .unpublished?:
            try await storage.discardWorkspace(job: job.id)
            _ = try await jobs.failAfterRecovery(job.id, message: "Interrupted backup was discarded.")
        case .published(let slug)?:
            try await storage.validateRecoveredPublication(job: job.id, slug: slug)
            _ = try await jobs.succeedAfterRecovery(job.id, reference: slug)
        case nil:
            _ = try await jobs.failAfterRecovery(job.id, message: "Interrupted backup did not start.")
        }
    }

    // Invoke when Core is reachable, including after app or Core restarts.
    func retryNotifications() async throws {
        for job in try await jobs.pendingNotifications() where job.kind == .backup {
            try await deliver(job)
        }
    }

    private func execute(_ job: SupervisorJob, operation: Backup, cleanFailure: CleanFailure) async {
        let completed: SupervisorJob
        do {
            let slug = try await operation(job)
            completed = try await jobs.succeed(job.id, reference: slug)
        } catch {
            let original = error
            do {
                try await cleanFailure(job, original)
                let failed = try await jobs.fail(job.id, message: "Backup creation failed.")
                do {
                    try await deliver(failed)
                } catch {
                    UnifiedLogging.supervisor.warning(
                        "backup job \(job.id.uuidString, privacy: .public) failure notification remains pending")
                }
            } catch {
                do {
                    try await jobs.requireRecovery(job.id)
                } catch {
                    UnifiedLogging.supervisor.error(
                        "unable to mark backup job \(job.id.uuidString, privacy: .public) for recovery")
                }
                UnifiedLogging.supervisor.error("backup job \(job.id.uuidString, privacy: .public) requires recovery")
            }
            return
        }
        do {
            try await deliver(completed)
        } catch {
            UnifiedLogging.supervisor.warning(
                "backup job \(job.id.uuidString, privacy: .public) completion notification remains pending")
        }
    }

    private func deliver(_ job: SupervisorJob) async throws {
        guard notificationsInFlight.insert(job.id).inserted else { return }
        defer { notificationsInFlight.remove(job.id) }
        try await notify(job)
        try await jobs.acknowledgeNotification(job.id)
    }
}
