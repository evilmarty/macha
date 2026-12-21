import Foundation

enum SupervisorBackupFreezeError: LocalizedError {
    case alreadyFrozen
    case notFrozen
    case invalidTimeout

    var errorDescription: String? {
        switch self {
        case .alreadyFrozen: "Backups are already frozen."
        case .notFrozen: "Backups are not currently frozen."
        case .invalidTimeout: "Freeze timeout must be a positive number of seconds."
        }
    }
}

actor SupervisorBackupFreezeController {
    static let defaultTimeout: TimeInterval = 600

    private struct FrozenState {
        let token: UUID
        let permit: UUID
        let timer: Task<Void, Never>
    }

    private let jobs: SupervisorJobs
    private let freezeCore: @Sendable () async throws -> Void
    private let thawCore: @Sendable () async throws -> Void
    private var state: FrozenState?
    private var transitioning = false

    init(
        jobs: SupervisorJobs,
        freezeCore: @escaping @Sendable () async throws -> Void,
        thawCore: @escaping @Sendable () async throws -> Void
    ) {
        self.jobs = jobs
        self.freezeCore = freezeCore
        self.thawCore = thawCore
    }

    deinit {
        state?.timer.cancel()
    }

    func isFrozen() -> Bool {
        state != nil
    }

    func freeze(timeout: TimeInterval = SupervisorBackupFreezeController.defaultTimeout) async throws {
        guard timeout > 0, timeout.isFinite else {
            throw SupervisorBackupFreezeError.invalidTimeout
        }
        guard state == nil else {
            throw SupervisorBackupFreezeError.alreadyFrozen
        }
        guard !transitioning else {
            throw SupervisorJobError.busy
        }
        transitioning = true
        defer { transitioning = false }

        let permit = try await jobs.beginLifecycleChange()
        do {
            try await freezeCore()
        } catch {
            do {
                try await jobs.endLifecycleChange(permit)
            } catch {
                UnifiedLogging.supervisor.error("unable to release freeze lifecycle permit after start failure")
            }
            throw error
        }

        let token = UUID()
        let timer = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            await self?.autoThaw(token: token)
        }
        state = FrozenState(token: token, permit: permit, timer: timer)
    }

    func thaw() async throws {
        guard let current = state else {
            throw SupervisorBackupFreezeError.notFrozen
        }
        guard !transitioning else {
            throw SupervisorJobError.busy
        }
        transitioning = true
        defer { transitioning = false }

        current.timer.cancel()
        try await thawCore()
        do {
            try await jobs.endLifecycleChange(current.permit)
        } catch {
            UnifiedLogging.supervisor.error("unable to release freeze lifecycle permit on thaw")
            throw error
        }
        state = nil
    }

    private func autoThaw(token: UUID) async {
        guard let current = state, current.token == token, !transitioning else { return }
        transitioning = true
        defer { transitioning = false }

        do {
            try await thawCore()
            try await jobs.endLifecycleChange(current.permit)
            state = nil
        } catch {
            UnifiedLogging.supervisor.error("automatic backup thaw failed")
        }
    }
}
