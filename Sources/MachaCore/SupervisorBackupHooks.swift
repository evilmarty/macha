import Foundation

struct SupervisorBackupHookFailure: LocalizedError {
    let operationError: (any Error)?
    let cleanupError: (any Error)?

    var errorDescription: String? {
        if let operationError, let cleanupError {
            return
                "Backup failed: \(operationError.localizedDescription) Core backup cleanup also failed: \(cleanupError.localizedDescription)"
        }
        if let cleanupError {
            return "Core backup cleanup failed: \(cleanupError.localizedDescription)"
        }
        if let operationError {
            return "Core backup start failed and requires reconciliation: \(operationError.localizedDescription)"
        }
        return "Core backup hook requires reconciliation."
    }
}

enum SupervisorBackupHooks {
    // The caller must serialize backups and persist a running-job record.
    // If cleanup fails or the process exits, recovery must reconcile the hook.
    static func perform<Value: Sendable>(
        start: @escaping @Sendable () async throws -> Void,
        archive: @escaping @Sendable () async throws -> Value,
        end: @escaping @Sendable () async throws -> Void
    ) async throws -> Value {
        try Task.checkCancellation()
        let operation: Result<Value, any Error>
        var startFailed = false
        do {
            do {
                try await start()
            } catch {
                startFailed = true
                throw error
            }
            try Task.checkCancellation()
            operation = .success(try await archive())
        } catch {
            operation = .failure(error)
        }

        // A failed start can leave pre-backup hooks running even after an end
        // attempt, so it remains a recovery-required failure.
        let cleanup = await Task.detached { try await end() }.result
        if startFailed || cleanup.failure != nil {
            throw SupervisorBackupHookFailure(
                operationError: operation.failure,
                cleanupError: cleanup.failure)
        }
        let value = try operation.get()
        try Task.checkCancellation()
        return value
    }
}

extension Result {
    fileprivate var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
