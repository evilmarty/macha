import Containerization
import Foundation

struct SupervisorBackupService: Sendable {
    struct Limits: Sendable {
        let archiveBytes: UInt64
        let expandedBytes: Int64
        let entries: Int
    }

    let router: SupervisorRouter
    private let backups: SupervisorBackupCoordinator
    private let restores: SupervisorRestoreCoordinator

    init(
        jobs: SupervisorJobs, storage: SupervisorBackupStorage, log: SupervisorLog,
        status: SupervisorStatusEndpoint,
        core: @escaping @Sendable () async throws -> LinuxContainer,
        image: Image, snapshots: SnapshotManager, kernel: Kernel, initfs: Mount,
        directory: URL, limits: Limits, output: any Writer, errors: any Writer,
        notify: @escaping @Sendable (SupervisorJob) async throws -> Void,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalizeRestore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restoreNeedsAttention: @escaping SupervisorRestoreCoordinator.Attention
    ) {
        let backups = SupervisorBackupCoordinator(jobs: jobs, notify: notify)
        let restores = SupervisorRestoreCoordinator(jobs: jobs, attention: restoreNeedsAttention, notify: notify)
        let runs = directory.appendingPathComponent("runs", isDirectory: true)
        let config = directory.appendingPathComponent("config", isDirectory: true)
        let importer = SupervisorBackupImporter(
            jobs: jobs, storage: storage, maxArchiveBytes: limits.archiveBytes,
            image: image, snapshots: snapshots, kernel: kernel, initfs: initfs, runs: runs, errors: errors
        )
        let remover = SupervisorBackupRemover(jobs: jobs, storage: storage)
        router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: log), jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: storage), status: status,
            listings: SupervisorBackupListingEndpoint(storage: storage),
            createBackup: SupervisorBackupCreateEndpoint { options in
                try await backups.startBackup(
                    options: options, storage: storage, core: core, image: image, snapshots: snapshots,
                    kernel: kernel, initfs: initfs, runs: runs, config: config,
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
        self.backups = backups
        self.restores = restores
    }

    func retryNotifications() async throws {
        try await backups.retryNotifications()
        try await restores.retryNotifications()
    }
}
