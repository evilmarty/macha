import Foundation

enum SupervisorRestoreRecovery {
    enum Outcome: Equatable {
        case ready
        case resumeRestoredCore(SupervisorJob)
    }

    // The caller must exclusively hold the runtime lifecycle lock. The
    // verification must prove that Core and all restore guests are stopped.
    static func reconcile(
        journal: SupervisorRestoreJournal, jobs: SupervisorJobs,
        verifyStopped: @Sendable () async throws -> Void
    ) async throws -> Outcome {
        try await verifyStopped()
        let state = try journal.inspect()
        let interrupted = try await jobs.interrupted()
        if state == .none {
            guard let interrupted else { return .ready }
            guard interrupted.kind == .restore else { throw SupervisorJobError.recoveryRequired }
            if interrupted.state == .succeeded {
                try await jobs.completeRestoreFinalizationIfHeld(interrupted.id)
                return .ready
            }
            _ = try await jobs.failAfterRecovery(interrupted.id, message: "Restore was interrupted before commit.")
            return .ready
        }

        let id: UUID
        switch state {
        case .none: return .ready
        case .building(let job), .prepared(let job), .committing(let job), .swapped(let job),
             .aborting(let job), .finalizing(let job):
            id = job
        }
        guard let job = try await jobs.get(id), job.kind == .restore else {
            throw SupervisorRestoreJournalError.recoveryRequired
        }
        if job.state == .running, interrupted?.id != job.id {
            throw SupervisorJobError.recoveryRequired
        }
        if let interrupted, interrupted.id != job.id {
            throw SupervisorJobError.recoveryRequired
        }

        switch state {
        case .building, .prepared, .aborting:
            guard job.state != .succeeded else { throw SupervisorRestoreJournalError.recoveryRequired }
            try journal.abort(job: job)
            if job.state == .running {
                _ = try await jobs.failAfterRecovery(job.id, message: "Restore was interrupted before commit.")
            }
            return .ready
        case .committing:
            guard job.state == .running else { throw SupervisorRestoreJournalError.recoveryRequired }
            try journal.commit(job: job.id)
            return .resumeRestoredCore(job)
        case .swapped:
            if job.state == .running {
                try journal.commit(job: job.id)
                return .resumeRestoredCore(job)
            }
            guard job.state == .succeeded else { throw SupervisorRestoreJournalError.recoveryRequired }
            try journal.finalize(job: job)
            try await jobs.completeRestoreFinalizationIfHeld(job.id)
            return .ready
        case .finalizing:
            guard job.state == .succeeded else { throw SupervisorRestoreJournalError.recoveryRequired }
            try journal.finalize(job: job)
            try await jobs.completeRestoreFinalizationIfHeld(job.id)
            return .ready
        case .none:
            return .ready
        }
    }
}
