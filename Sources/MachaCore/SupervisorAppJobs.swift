import Foundation

actor SupervisorAppJobs {
    typealias Operation = @Sendable () async throws -> Void
    typealias Notify = @Sendable (SupervisorJob) async throws -> Void
    typealias Report = @Sendable (String) -> Void

    private let jobs: SupervisorJobs
    private let notify: Notify
    private let report: Report
    private var notificationsInFlight: Set<UUID> = []

    init(jobs: SupervisorJobs, notify: @escaping Notify, report: @escaping Report) {
        self.jobs = jobs
        self.notify = notify
        self.report = report
    }

    func start(
        _ kind: SupervisorJob.Kind, slug: String,
        operation: @escaping Operation
    ) async throws -> (SupervisorJob, Task<SupervisorJob, any Error>) {
        guard kind.isApp, SupervisorAppRecord.validSlug(slug) else {
            throw SupervisorJobError.invalidTransition
        }
        let job = try await jobs.start(kind)
        let task = Task { try await self.execute(job, slug: slug, operation: operation) }
        return (job, task)
    }

    func retryNotifications() async throws {
        for job in try await jobs.pendingNotifications() where job.kind.isApp {
            try await deliver(job)
        }
    }

    private func execute(
        _ job: SupervisorJob, slug: String,
        operation: Operation
    ) async throws -> SupervisorJob {
        let completed: SupervisorJob
        do {
            try await operation()
            completed = try await jobs.succeed(job.id, reference: slug)
        } catch {
            let original = error
            if case SupervisorAppRuntimeError.cleanup = original {
                do {
                    try await jobs.requireRecovery(job.id)
                    report("App job \(job.id.uuidString.lowercased()) requires recovery.")
                } catch {
                    report("App job \(job.id.uuidString.lowercased()) could not be marked for recovery.")
                }
            } else {
                do {
                    let failed = try await jobs.fail(job.id, message: "App operation failed.")
                    do { try await deliver(failed) } catch {
                        report("App job \(job.id.uuidString.lowercased()) notification will be retried.")
                    }
                } catch {
                    report("App job \(job.id.uuidString.lowercased()) could not be finalized.")
                }
            }
            throw original
        }
        do { try await deliver(completed) } catch {
            report("App job \(job.id.uuidString.lowercased()) notification will be retried.")
        }
        return completed
    }

    private func deliver(_ job: SupervisorJob) async throws {
        guard notificationsInFlight.insert(job.id).inserted else { return }
        defer { notificationsInFlight.remove(job.id) }
        try await notify(job)
        try await jobs.acknowledgeNotification(job.id)
    }
}
