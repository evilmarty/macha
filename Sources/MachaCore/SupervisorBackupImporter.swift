import Foundation

struct SupervisorBackupImporter: Sendable {
    typealias Inspect = @Sendable (URL) async throws -> SupervisorBackupMetadataInspector.Result

    let jobs: SupervisorJobs
    let storage: SupervisorBackupStorage
    let maxArchiveBytes: UInt64
    let inspect: Inspect

    init(
        jobs: SupervisorJobs, storage: SupervisorBackupStorage, maxArchiveBytes: UInt64,
        inspect: @escaping Inspect
    ) {
        self.jobs = jobs
        self.storage = storage
        self.maxArchiveBytes = maxArchiveBytes
        self.inspect = inspect
    }

    init(jobs: SupervisorJobs, storage: SupervisorBackupStorage, maxArchiveBytes: UInt64) {
        self.init(jobs: jobs, storage: storage, maxArchiveBytes: maxArchiveBytes) { workspace in
            try SupervisorBackupMetadataInspector.inspect(workspace: workspace, maxArchiveBytes: maxArchiveBytes)
        }
    }

    func importBackup(
        _ upload: SupervisorUploadFile, locations: [SupervisorBackupLocation],
        filename: String?
    ) async throws -> String {
        let targets = locations.isEmpty ? [.local] : locations
        var importedSlug: String?
        for location in targets {
            importedSlug = try await importBackup(upload, location: location, filename: filename)
        }
        guard let importedSlug else { throw SupervisorBackupStorageError.invalidArchive }
        return importedSlug
    }

    func importBackup(
        _ upload: SupervisorUploadFile, location: SupervisorBackupLocation,
        filename: String?
    ) async throws -> String {
        let job = try await jobs.start(.importBackup)
        let provisional = String(job.id.uuidString.lowercased().prefix(8))
        var workspaceCreated = false
        var published = false
        do {
            let workspace = try await storage.createWorkspace(job: job.id, slug: provisional, location: location)
            workspaceCreated = true
            try await storage.stageUpload(
                job: job.id, slug: provisional, location: location,
                upload: upload, maxArchiveBytes: maxArchiveBytes)
            let inspection = try await inspect(workspace.appendingPathComponent("output", isDirectory: true))
            try Task.checkCancellation()
            try await storage.publishInspected(
                job: job.id, provisional: provisional, location: location,
                inspection: inspection, maxArchiveBytes: maxArchiveBytes)
            published = true
            _ = try await jobs.succeed(job.id, reference: inspection.metadata.slug)
            return inspection.metadata.slug
        } catch {
            let original = error
            do {
                try await jobs.requireRecovery(job.id)
                guard workspaceCreated, !published else { throw SupervisorJobError.recoveryRequired }
                if case SupervisorRestorePipeline.Error.recoveryRequired = original {
                    throw SupervisorJobError.recoveryRequired
                }
                if case SupervisorBackupStorageError.uncertainPublication = original {
                    throw SupervisorJobError.recoveryRequired
                }
                try await storage.discardWorkspace(job: job.id)
                _ = try await jobs.failAfterRecovery(job.id, message: "Backup import failed.")
            } catch {
                UnifiedLogging.supervisor.error(
                    "backup import \(job.id.uuidString, privacy: .public) requires manual attention")
                throw SupervisorJobError.recoveryRequired
            }
            throw original
        }
    }

    // Call only after independently establishing that all helper guests have stopped.
    func recoverInterrupted(guestsStopped: Bool) async throws {
        guard let job = try await jobs.interrupted(), job.kind == .importBackup else {
            throw SupervisorJobError.invalidTransition
        }
        guard guestsStopped else { throw SupervisorJobError.recoveryRequired }
        switch try await storage.recoverIfPresent(job: job.id) {
        case .unpublished?:
            try await storage.discardWorkspace(job: job.id)
            _ = try await jobs.failAfterRecovery(job.id, message: "Interrupted backup import was discarded.")
        case .published(let slug)?:
            try await storage.validateRecoveredPublication(job: job.id, slug: slug)
            _ = try await jobs.succeedAfterRecovery(job.id, reference: slug)
        case nil:
            _ = try await jobs.failAfterRecovery(job.id, message: "Interrupted backup import did not start.")
        }
    }
}
