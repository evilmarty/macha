import Containerization
import Foundation

actor SupervisorRestoreCoordinator {
    typealias Notify = @Sendable (SupervisorJob) async throws -> Void
    enum FailureStage: Sendable { case validation, restoration, finalization }
    typealias Attention = @Sendable (SupervisorJob, FailureStage) async -> Void

    private let jobs: SupervisorJobs
    private let notify: Notify
    private let attention: Attention
    private var notificationsInFlight: Set<UUID> = []
    private var finalizationInFlight: Set<UUID> = []

    init(jobs: SupervisorJobs, attention: @escaping Attention, notify: @escaping Notify) {
        self.jobs = jobs
        self.attention = attention
        self.notify = notify
    }

    func startRestore(
        slug: String, options: SupervisorRestoreRequest, storage: SupervisorBackupStorage,
        directory: URL, image: Image,
        currentCoreVersion: String = CoreVersion.minimumSupportedString,
        maxEntries: Int, maxBytes: Int64, maxArchiveBytes: UInt64,
        apps: SupervisorAppsEndpoint? = nil,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalize: @escaping @Sendable (SupervisorJob) async throws -> Void
    ) async throws -> SupervisorJob {
        try await startRestore(
            background: options.background,
            validate: { job in
                try await SupervisorRestorePipeline.stageAndValidate(
                    job: job, slug: slug, options: options, storage: storage, image: image,
                    currentCoreVersion: currentCoreVersion,
                    maxEntries: maxEntries, maxBytes: maxBytes, maxArchiveBytes: maxArchiveBytes
                )
            },
            shouldRestartCore: { prepared in prepared.restoreHomeAssistant },
            stopCore: stopCore,
            restore: { job, prepared in
                let stoppedApps: [String]
                if let apps, !prepared.restoreAddons.isEmpty {
                    stoppedApps = try await apps.stopAppsForBackup(Array(prepared.restoreAddons).sorted())
                } else {
                    stoppedApps = []
                }
                let registry = await apps?.appRegistry()
                do {
                    try await SupervisorRestorePipeline.restore(
                        prepared.archive, job: job, directory: directory,
                        restoreHomeAssistant: prepared.restoreHomeAssistant,
                        restoreDatabase: prepared.restoreDatabase,
                        folders: prepared.restoreFolders,
                        addons: prepared.restoreAddons,
                        registry: registry,
                        image: image
                    )
                } catch {
                    if let apps, !stoppedApps.isEmpty {
                        await apps.restartAppsAfterBackup(stoppedApps)
                    }
                    throw error
                }
                if let apps, !stoppedApps.isEmpty {
                    await apps.restartAppsAfterBackup(stoppedApps)
                }
            },
            restartCore: restartCore,
            finalize: { job, prepared in
                try await storage.discardWorkspaceIfPresent(job: job.id)
                if prepared.restoreHomeAssistant {
                    try await finalize(job)
                }
            }
        )
    }

    // The caller must serialize Core lifecycle changes throughout the job.
    // Restart must wait until restored Core is ready, not merely launched.
    func startRestore<Archive: Sendable>(
        background: Bool = true,
        validate: @escaping @Sendable (SupervisorJob) async throws -> Archive,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restore: @escaping @Sendable (SupervisorJob, Archive) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalize: @escaping @Sendable (SupervisorJob) async throws -> Void
    ) async throws -> SupervisorJob {
        try await startRestore(
            background: background,
            validate: validate,
            shouldRestartCore: { _ in true },
            stopCore: stopCore,
            restore: restore,
            restartCore: restartCore,
            finalize: { job, _ in try await finalize(job) }
        )
    }

    private func startRestore<Archive: Sendable>(
        background: Bool,
        validate: @escaping @Sendable (SupervisorJob) async throws -> Archive,
        shouldRestartCore: @escaping @Sendable (Archive) -> Bool,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restore: @escaping @Sendable (SupervisorJob, Archive) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalize: @escaping @Sendable (SupervisorJob, Archive) async throws -> Void
    ) async throws -> SupervisorJob {
        let job = try await jobs.start(.restore)
        if background {
            Task {
                await execute(
                    job, validate: validate, shouldRestartCore: shouldRestartCore,
                    stopCore: stopCore, restore: restore, restartCore: restartCore,
                    finalize: finalize)
            }
            return job
        }
        await execute(
            job, validate: validate, shouldRestartCore: shouldRestartCore,
            stopCore: stopCore, restore: restore, restartCore: restartCore,
            finalize: finalize)
        return try await jobs.get(job.id) ?? job
    }

    func retryNotifications() async throws {
        for job in try await jobs.pendingNotifications()
        where job.kind == .restore && !finalizationInFlight.contains(job.id) {
            try await deliver(job)
        }
    }

    private func execute<Archive: Sendable>(
        _ job: SupervisorJob,
        validate: @Sendable (SupervisorJob) async throws -> Archive,
        shouldRestartCore: @Sendable (Archive) -> Bool,
        stopCore: @Sendable (SupervisorJob) async throws -> Void,
        restore: @Sendable (SupervisorJob, Archive) async throws -> Void,
        restartCore: @Sendable (SupervisorJob) async throws -> Void,
        finalize: @Sendable (SupervisorJob, Archive) async throws -> Void
    ) async {
        let archive: Archive
        finalizationInFlight.insert(job.id)
        defer { finalizationInFlight.remove(job.id) }
        do {
            _ = await jobs.updateProgress(job.id, progress: 15, stage: "validating")
            archive = try await validate(job)
        } catch SupervisorRestorePipeline.Error.recoveryRequired {
            await requireManualAttention(job, stage: .validation)
            return
        } catch {
            let failed: SupervisorJob
            do {
                failed = try await jobs.fail(job.id, message: "Restore archive validation failed.")
            } catch {
                await requireManualAttention(job, stage: .validation)
                return
            }
            do {
                try await deliver(failed)
            } catch {
                UnifiedLogging.supervisor.warning(
                    "restore job \(job.id.uuidString, privacy: .public) validation notification remains pending")
            }
            return
        }

        let needsCoreLifecycle = shouldRestartCore(archive)
        do {
            if needsCoreLifecycle {
                try await stopCore(job)
            }
            _ = await jobs.updateProgress(job.id, progress: 45, stage: "restoring")
            try await restore(job, archive)
            if needsCoreLifecycle {
                _ = await jobs.updateProgress(job.id, progress: 80, stage: "restarting")
                try await restartCore(job)
            }
        } catch {
            await requireManualAttention(job, stage: .restoration)
            return
        }

        let completed: SupervisorJob
        do {
            _ = await jobs.updateProgress(job.id, progress: 95, stage: "finalizing")
            completed = try await jobs.succeedRestoreForFinalization(job.id)
        } catch {
            do {
                try await jobs.requireRecovery(job.id)
            } catch {
                UnifiedLogging.supervisor.error(
                    "unable to mark restore completion \(job.id.uuidString, privacy: .public) for recovery")
            }
            UnifiedLogging.supervisor.error(
                "restore job \(job.id.uuidString, privacy: .public) completion requires attention")
            await attention(job, .finalization)
            return
        }
        do {
            try await finalize(completed, archive)
            try await jobs.completeRestoreFinalization(job.id)
        } catch {
            do {
                try await jobs.requireFinalizationRecovery(job.id)
            } catch {
                UnifiedLogging.supervisor.error(
                    "unable to mark restore cleanup \(job.id.uuidString, privacy: .public) for recovery")
            }
            UnifiedLogging.supervisor.error(
                "restore job \(job.id.uuidString, privacy: .public) cleanup requires manual attention")
            await attention(job, .finalization)
            return
        }
        do {
            try await deliver(completed)
        } catch {
            UnifiedLogging.supervisor.warning(
                "restore job \(job.id.uuidString, privacy: .public) completion notification remains pending")
        }
    }

    private func requireManualAttention(_ job: SupervisorJob, stage: FailureStage) async {
        do {
            try await jobs.requireRecovery(job.id)
        } catch {
            UnifiedLogging.supervisor.error(
                "unable to mark restore job \(job.id.uuidString, privacy: .public) for recovery")
        }
        UnifiedLogging.supervisor.error("restore job \(job.id.uuidString, privacy: .public) requires manual attention")
        await attention(job, stage)
    }

    private func deliver(_ job: SupervisorJob) async throws {
        guard notificationsInFlight.insert(job.id).inserted else { return }
        defer { notificationsInFlight.remove(job.id) }
        try await notify(job)
        try await jobs.acknowledgeNotification(job.id)
    }
}
