import Foundation
import XCTest
@testable import MachaCore

private actor AppJobGate {
    private var entered = false
    private var entry: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    func run() async {
        entered = true
        entry?.resume()
        entry = nil
        await withCheckedContinuation { completion = $0 }
    }

    func wait() async {
        if entered { return }
        await withCheckedContinuation { entry = $0 }
    }

    func release() {
        completion?.resume()
        completion = nil
    }
}

private actor AppJobNotifications {
    private(set) var received: [SupervisorJob] = []
    func append(_ job: SupervisorJob) { received.append(job) }
}

final class SupervisorAppJobsTests: XCTestCase {
    func testAppJobsAreVisibleAndSerializeWithBackups() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let notifications = AppJobNotifications()
        let coordinator = SupervisorAppJobs(jobs: jobs, notify: { await notifications.append($0) }, report: { _ in })
        let gate = AppJobGate()
        let (job, task) = try await coordinator.start(.appInstall, slug: "core_example") { await gate.run() }
        await gate.wait()
        let active = try await jobs.currentReported()
        XCTAssertEqual(active.first?.id, job.id)
        do {
            _ = try await jobs.start(.backup)
            XCTFail("An app job must block backup jobs")
        } catch SupervisorJobError.busy {}
        await gate.release()
        let completed = try await task.value
        XCTAssertEqual(completed.state, .succeeded)
        XCTAssertEqual(completed.reference, "core_example")
        let saved = try await jobs.get(job.id)
        XCTAssertEqual(saved?.notificationDelivered, true)
        let sent = await notifications.received
        XCTAssertEqual(sent.first?.id, job.id)
    }

    func testAppJobFailureIsRecordedWithoutErrorDetails() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: directory)
        let coordinator = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { _ in })
        let (job, task) = try await coordinator.start(.appUpdate, slug: "core_example") {
            throw CocoaError(.fileReadUnknown)
        }
        do {
            _ = try await task.value
            XCTFail("Expected failure")
        } catch is CocoaError {}
        let failed = try await jobs.get(job.id)
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertEqual(failed?.error, "App operation failed.")
        XCTAssertEqual(failed?.notificationDelivered, true)
    }
}
