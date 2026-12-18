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
        status: SupervisorStatusEndpoint, apps: SupervisorAppsEndpoint, ingress: SupervisorIngress,
        core: @escaping @Sendable () async throws -> LinuxContainer,
        coreSocket: URL,
        image: Image, snapshots: SnapshotManager, kernel: Kernel, initfs: Mount,
        directory: URL, config: URL, limits: Limits, output: any Writer, errors: any Writer,
        notify: @escaping @Sendable (SupervisorJob) async throws -> Void,
        checkCore: @escaping SupervisorHTTPTransport.Handler,
        restartRunningCore: @escaping @Sendable () async throws -> Void,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalizeRestore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restoreNeedsAttention: @escaping SupervisorRestoreCoordinator.Attention
    ) {
        let backups = SupervisorBackupCoordinator(jobs: jobs, notify: notify)
        let restores = SupervisorRestoreCoordinator(jobs: jobs, attention: restoreNeedsAttention, notify: notify)
        let runs = directory.appendingPathComponent("runs", isDirectory: true)
        let ssl = directory.appendingPathComponent("ssl", isDirectory: true)
        let importer = SupervisorBackupImporter(
            jobs: jobs, storage: storage, maxArchiveBytes: limits.archiveBytes,
            image: image, snapshots: snapshots, kernel: kernel, initfs: initfs, runs: runs, errors: errors
        )
        let remover = SupervisorBackupRemover(jobs: jobs, storage: storage)
        router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: log), jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage), status: status, apps: apps, ingress: ingress,
            coreCheck: SupervisorCoreCheckEndpoint(check: checkCore, report: { message in
                do { try log.record(message) }
                catch { NSLog("macha: unable to write Core check log") }
            }),
            coreRestart: SupervisorCoreRestartEndpoint(restart: restartRunningCore, report: { message in
                do { try log.record(message) }
                catch { NSLog("macha: unable to write Core restart log") }
            }),
            listings: SupervisorBackupListingEndpoint(storage: storage),
            createBackup: SupervisorBackupCreateEndpoint { options in
                try await backups.startBackup(
                    options: options, storage: storage, core: core, coreSocket: coreSocket,
                    image: image, snapshots: snapshots,
                    kernel: kernel, initfs: initfs, runs: runs, config: config, ssl: ssl,
                    maxEntries: limits.entries, maxBytes: limits.expandedBytes,
                    maxArchiveBytes: limits.archiveBytes, output: output, errors: errors
                )
            },
            restoreBackup: SupervisorBackupRestoreEndpoint { slug, options in
                try await restores.startRestore(
                    slug: slug, options: options, storage: storage, directory: directory,
                    image: image, snapshots: snapshots, kernel: kernel, initfs: initfs, runs: runs,
                    maxEntries: limits.entries, maxBytes: limits.expandedBytes,
                    maxArchiveBytes: limits.archiveBytes, output: output, errors: errors,
                    stopCore: stopCore, restartCore: restartCore, finalize: finalizeRestore
                )
            },
            uploadBackup: SupervisorBackupUploadEndpoint { upload, location, filename in
                try await importer.importBackup(upload, location: location, filename: filename)
            },
            deleteBackup: SupervisorBackupDeleteEndpoint { slug, locations in
                try await remover.remove(slug: slug, locations: locations)
            }
        )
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
        case .appInstall, .appUpdate, .appRemove, .appStart, .appStop, .appRestart, .appOptions:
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
