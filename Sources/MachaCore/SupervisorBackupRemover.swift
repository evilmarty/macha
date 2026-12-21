import Foundation

struct SupervisorBackupRemover: Sendable {
    let jobs: SupervisorJobs
    let storage: SupervisorBackupStorage

    func remove(slug: String, locations: Set<SupervisorBackupLocation>?) async throws {
        let job = try await jobs.start(.deleteBackup)
        var deleted = false
        do {
            try await storage.delete(slug: slug, locations: locations)
            deleted = true
            _ = try await jobs.succeed(job.id, reference: slug)
        } catch {
            let original = error
            do {
                if deleted { throw SupervisorJobError.recoveryRequired }
                if case SupervisorBackupStorageError.uncertainDeletion = original {
                    throw SupervisorJobError.recoveryRequired
                }
                _ = try await jobs.fail(job.id, message: "Backup deletion failed.")
            } catch {
                do {
                    try await jobs.requireRecovery(job.id)
                } catch {
                    UnifiedLogging.supervisor.error(
                        "unable to mark backup deletion \(job.id.uuidString, privacy: .public) for recovery")
                }
                UnifiedLogging.supervisor.error(
                    "backup deletion \(job.id.uuidString, privacy: .public) requires manual attention")
                throw SupervisorJobError.recoveryRequired
            }
            throw original
        }
    }
}
