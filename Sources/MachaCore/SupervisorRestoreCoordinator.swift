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
        directory: URL, image: Image, snapshots: SnapshotManager, kernel: Kernel, initfs: Mount,
        runs: URL, maxEntries: Int, maxBytes: Int64, maxArchiveBytes: UInt64,
        output: any Writer, errors: any Writer,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalize: @escaping @Sendable (SupervisorJob) async throws -> Void
    ) async throws -> SupervisorJob {
        try await startRestore(
            validate: { job in
                try await SupervisorRestorePipeline.stageAndValidate(
                    job: job, slug: slug, options: options, storage: storage, image: image,
                    snapshots: snapshots, kernel: kernel, initfs: initfs, runs: runs,
                    maxEntries: maxEntries, maxBytes: maxBytes, maxArchiveBytes: maxArchiveBytes,
                    errors: errors
                )
            },
            stopCore: stopCore,
            restore: { job, prepared in
                try await SupervisorRestorePipeline.restore(
                    prepared.archive, job: job, directory: directory,
                    restoreDatabase: prepared.restoreDatabase, restoreSSL: options.restoreSSL,
                    image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
                    runs: runs, output: output, errors: errors
                )
            },
            restartCore: restartCore,
            finalize: { job in
                try await storage.discardWorkspaceIfPresent(job: job.id)
                try await finalize(job)
            }
        )
    }

    // The caller must serialize Core lifecycle changes throughout the job.
    // Restart must wait until restored Core is ready, not merely launched.
    func startRestore<Archive: Sendable>(
        validate: @escaping @Sendable (SupervisorJob) async throws -> Archive,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restore: @escaping @Sendable (SupervisorJob, Archive) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalize: @escaping @Sendable (SupervisorJob) async throws -> Void
    ) async throws -> SupervisorJob {
        let job = try await jobs.start(.restore)
        Task {
            await execute(job, validate: validate, stopCore: stopCore, restore: restore,
                          restartCore: restartCore, finalize: finalize)
        }
        return job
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
        stopCore: @Sendable (SupervisorJob) async throws -> Void,
        restore: @Sendable (SupervisorJob, Archive) async throws -> Void,
        restartCore: @Sendable (SupervisorJob) async throws -> Void,
        finalize: @Sendable (SupervisorJob) async throws -> Void
    ) async {
        let archive: Archive
        finalizationInFlight.insert(job.id)
        defer { finalizationInFlight.remove(job.id) }
        do {
            archive = try await validate(job)
        } catch IsolatedBackupHelperError.cleanup {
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
                NSLog("macha: restore job %@ validation notification remains pending", job.id.uuidString)
            }
            return
        }

        do {
            try await stopCore(job)
            try await restore(job, archive)
            try await restartCore(job)
        } catch {
            await requireManualAttention(job, stage: .restoration)
            return
        }

        let completed: SupervisorJob
        do {
            completed = try await jobs.succeedRestoreForFinalization(job.id)
        } catch {
            do {
                try await jobs.requireRecovery(job.id)
            } catch {
                NSLog("macha: unable to mark restore completion %@ for recovery", job.id.uuidString)
            }
            NSLog("macha: restore job %@ completion requires attention", job.id.uuidString)
            await attention(job, .finalization)
            return
        }
        do {
            try await finalize(completed)
            try await jobs.completeRestoreFinalization(job.id)
        } catch {
            do {
                try await jobs.requireFinalizationRecovery(job.id)
            } catch {
                NSLog("macha: unable to mark restore cleanup %@ for recovery", job.id.uuidString)
            }
            NSLog("macha: restore job %@ cleanup requires manual attention", job.id.uuidString)
            await attention(job, .finalization)
            return
        }
        do {
            try await deliver(completed)
        } catch {
            NSLog("macha: restore job %@ completion notification remains pending", job.id.uuidString)
        }
    }

    private func requireManualAttention(_ job: SupervisorJob, stage: FailureStage) async {
        do {
            try await jobs.requireRecovery(job.id)
        } catch {
            NSLog("macha: unable to mark restore job %@ for recovery", job.id.uuidString)
        }
        NSLog("macha: restore job %@ requires manual attention", job.id.uuidString)
        await attention(job, stage)
    }

    private func deliver(_ job: SupervisorJob) async throws {
        guard notificationsInFlight.insert(job.id).inserted else { return }
        defer { notificationsInFlight.remove(job.id) }
        try await notify(job)
        try await jobs.acknowledgeNotification(job.id)
    }
}
