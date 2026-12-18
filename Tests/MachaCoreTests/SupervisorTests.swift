import Containerization
import Foundation
import XCTest
@testable import MachaCore

private final class RecordedProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func record(_ event: RuntimeEvent) {
        switch event {
        case .progress(let message), .downloadProgress(let message, _):
            lock.withLock { values.append(message) }
        default: break
        }
    }

    func messages() -> [String] {
        lock.withLock { values }
    }
}

private struct TestFailure: LocalizedError {
    var errorDescription: String? { "test failure" }
}

private actor FakeRuntime: SupervisorRuntime {
    var starts = 0
    var stops = 0
    var failStart = false
    var blockStart = false
    var failOnCancellation = false
    var delayStop = false
    var stopRefusal: SupervisorLifecycleError?
    var report: (@Sendable (RuntimeEvent) -> Void)?

    func setFailStart() { failStart = true }
    func setBlockStart() { blockStart = true }
    func setFailOnCancellation() { blockStart = true; failOnCancellation = true }
    func setDelayStop() { delayStop = true }
    func setStopRefusal(_ error: SupervisorLifecycleError) { stopRefusal = error }
    func counts() -> (Int, Int) { (starts, stops) }
    func isReadyToReport() -> Bool { report != nil }
    func failUnexpectedly() { report?(.failed("unexpected exit")) }
    func reportDiscoveryWarning() { report?(.discoveryWarning("Discovery unavailable")) }
    func reportWaiting() { report?(.progress("Waiting for Core to respond")) }
    func reportDownload(_ progress: Double) { report?(.downloadProgress("Downloading Core", progress)) }
    func reportEndpoints(_ addresses: [String]) { report?(.endpoints(addresses)) }

    func start(report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String] {
        starts += 1
        self.report = report
        if blockStart {
            do { try await Task.sleep(for: .seconds(60)) }
            catch {
                if failOnCancellation { throw TestFailure() }
                throw error
            }
        }
        if failStart { throw TestFailure() }
        report(.progress("Waiting"))
        return ["http://127.0.0.1:8123"]
    }

    func stop() async throws {
        stops += 1
        if delayStop { try await Task.sleep(for: .milliseconds(300)) }
        if let stopRefusal { throw stopRefusal }
    }
}

@MainActor
final class SupervisorTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for state")
    }

    func testCoreImageDownloadReportsProgressOnlyWithoutInstalledRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try MachaRuntime(directory: directory)
        let store = try ImageStore(path: directory.appendingPathComponent("images"))
        let progress = RecordedProgress()

        do {
            _ = try await runtime.installedImage(store: store, reference: "", report: progress.record)
            XCTFail("An invalid image reference must fail")
        } catch {}
        XCTAssertEqual(progress.messages(), ["Downloading Home Assistant Core"])

        try Data("{".utf8).write(to: directory.appendingPathComponent("installed-image.plist"))
        let cachedProgress = RecordedProgress()
        do {
            _ = try await runtime.installedImage(store: store, reference: "", report: cachedProgress.record)
            XCTFail("An invalid installation record must fail")
        } catch {}
        XCTAssertEqual(cachedProgress.messages(), ["Preparing Home Assistant Core"])
    }

    func testDownloadProgressCoalescesUpdatesAndLogsPhaseOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = try SupervisorLog(directory: directory)
        let runtime = FakeRuntime()
        await runtime.setBlockStart()
        let supervisor = Supervisor(runtime: runtime, log: log)
        var states: [CoreState] = []
        supervisor.onChange = { states.append($0) }
        supervisor.start()
        for _ in 0..<200 {
            if await runtime.isReadyToReport() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let ready = await runtime.isReadyToReport()
        XCTAssertTrue(ready)
        await runtime.reportDownload(0.101)
        try await waitUntil { supervisor.state == .downloading("Downloading Core", 0.101) }
        await runtime.reportDownload(0.102)
        await runtime.reportDownload(0.109)
        await runtime.reportDownload(0.11)
        try await waitUntil { supervisor.state == .downloading("Downloading Core", 0.11) }
        XCTAssertFalse(states.contains(.downloading("Downloading Core", 0.102)))
        XCTAssertFalse(states.contains(.downloading("Downloading Core", 0.109)))
        XCTAssertEqual(try log.read().components(separatedBy: "Core downloading: Downloading Core").count - 1, 1)

        await runtime.reportWaiting()
        try await waitUntil { supervisor.state == .starting("Waiting for Core to respond") }
        await runtime.reportDownload(0.11)
        try await waitUntil { supervisor.state == .downloading("Downloading Core", 0.11) }
        XCTAssertEqual(try log.read().components(separatedBy: "Core downloading: Downloading Core").count - 1, 2)
        try await supervisor.shutdown()
    }

    func testStartRestartAndStopAreSerialized() async throws {
        let runtime = FakeRuntime()
        let supervisor = Supervisor(runtime: runtime)
        supervisor.start()
        supervisor.start()
        try await waitUntil { if case .running = supervisor.state { true } else { false } }
        supervisor.restart()
        supervisor.restart()
        try await waitUntil { if case .running = supervisor.state { true } else { false } }
        supervisor.stop()
        supervisor.stop()
        try await waitUntil { supervisor.state == .stopped }
        let counts = await runtime.counts()
        XCTAssertEqual(counts.0, 2)
        XCTAssertEqual(counts.1, 2)
    }

    func testStartupAndUnexpectedFailuresAreVisible() async throws {
        let failing = FakeRuntime()
        await failing.setFailStart()
        let first = Supervisor(runtime: failing)
        first.start()
        try await waitUntil { first.state == .failed("test failure") }

        let runtime = FakeRuntime()
        let second = Supervisor(runtime: runtime)
        second.start()
        try await waitUntil { if case .running = second.state { true } else { false } }
        await runtime.failUnexpectedly()
        try await waitUntil { second.state == .failed("unexpected exit") }
    }

    func testLifecycleAndDiscoveryEventsAreRecorded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = try SupervisorLog(directory: directory)
        let runtime = FakeRuntime()
        let supervisor = Supervisor(runtime: runtime, log: log)
        var warning: String?
        supervisor.onDiscoveryWarning = { warning = $0 }
        supervisor.start()
        try await waitUntil { if case .running = supervisor.state { true } else { false } }
        await runtime.reportDiscoveryWarning()
        try await waitUntil { warning != nil }
        await runtime.failUnexpectedly()
        try await waitUntil { supervisor.state == .failed("unexpected exit") }

        let contents = try log.read()
        XCTAssertTrue(contents.contains("Core starting: Preparing Core"))
        XCTAssertTrue(contents.contains("Core running"))
        XCTAssertTrue(contents.contains("Discovery warning: Discovery unavailable"))
        XCTAssertTrue(contents.contains("Core failed: unexpected exit"))
    }

    func testEndpointChangesUpdateRunningState() async throws {
        let runtime = FakeRuntime()
        let supervisor = Supervisor(runtime: runtime)
        supervisor.start()
        try await waitUntil { supervisor.state == .running(["http://127.0.0.1:8123"]) }
        await runtime.reportWaiting()
        try await waitUntil { supervisor.state == .starting("Waiting for Core to respond") }
        await runtime.reportEndpoints(["http://127.0.0.1:18924"])
        try await waitUntil { supervisor.state == .running(["http://127.0.0.1:18924"]) }
    }

    func testDiscoveryFailureDoesNotMarkCoreAsFailed() async throws {
        let runtime = FakeRuntime()
        let supervisor = Supervisor(runtime: runtime)
        var warning: String?
        supervisor.onDiscoveryWarning = { warning = $0 }
        supervisor.start()
        try await waitUntil { if case .running = supervisor.state { true } else { false } }
        await runtime.reportDiscoveryWarning()
        try await waitUntil { warning != nil }
        XCTAssertEqual(warning, "Discovery unavailable")
        XCTAssertEqual(supervisor.state, .running(["http://127.0.0.1:8123"]))
    }

    func testShutdownCancelsStartupAndStopsRuntime() async throws {
        let runtime = FakeRuntime()
        await runtime.setBlockStart()
        let supervisor = Supervisor(runtime: runtime)
        supervisor.start()
        try await Task.sleep(for: .milliseconds(30))
        try await supervisor.shutdown()
        XCTAssertEqual(supervisor.state, .stopped)
        let counts = await runtime.counts()
        XCTAssertEqual(counts.0, 1)
        XCTAssertEqual(counts.1, 1)
    }

    func testShutdownSurfacesStartupCleanupFailure() async throws {
        let runtime = FakeRuntime()
        await runtime.setFailOnCancellation()
        let supervisor = Supervisor(runtime: runtime)
        supervisor.start()
        try await Task.sleep(for: .milliseconds(30))
        do {
            try await supervisor.shutdown()
            XCTFail("Cleanup failure must be reported")
        } catch {
            XCTAssertEqual(error.localizedDescription, "test failure")
            XCTAssertEqual(supervisor.state, .failed("test failure"))
        }
    }

    func testShutdownHasDeadline() async throws {
        let runtime = FakeRuntime()
        await runtime.setDelayStop()
        let supervisor = Supervisor(runtime: runtime, shutdownTimeout: .milliseconds(50))
        do {
            try await supervisor.shutdown()
            XCTFail("Shutdown should time out")
        } catch {
            XCTAssertEqual(supervisor.state, .failed("Core did not stop within 30 seconds."))
        }
    }

    func testBusyStopRestartAndQuitKeepRunningState() async throws {
        let runtime = FakeRuntime()
        let supervisor = Supervisor(runtime: runtime)
        var errors: [String] = []
        supervisor.onActionError = { errors.append($0) }
        supervisor.start()
        try await waitUntil { if case .running = supervisor.state { true } else { false } }
        await runtime.setStopRefusal(.busy)
        supervisor.stop()
        try await waitUntil { errors.count == 1 }
        XCTAssertEqual(supervisor.state, .running(["http://127.0.0.1:8123"]))
        supervisor.restart()
        try await waitUntil { errors.count == 2 }
        XCTAssertEqual(supervisor.state, .running(["http://127.0.0.1:8123"]))
        do {
            try await supervisor.shutdown()
            XCTFail("Quit should be rejected while a job is running")
        } catch is SupervisorLifecycleError {}
        XCTAssertEqual(supervisor.state, .running(["http://127.0.0.1:8123"]))
        await runtime.reportEndpoints(["http://127.0.0.1:18924"])
        try await waitUntil { supervisor.state == .running(["http://127.0.0.1:18924"]) }
        let counts = await runtime.counts()
        XCTAssertEqual(counts.0, 1)
    }

    func testBusyQuitDuringStopRestoresRunningState() async throws {
        let runtime = FakeRuntime()
        let supervisor = Supervisor(runtime: runtime)
        supervisor.start()
        try await waitUntil { if case .running = supervisor.state { true } else { false } }
        await runtime.setDelayStop()
        await runtime.setStopRefusal(.busy)
        supervisor.stop()
        XCTAssertEqual(supervisor.state, .stopping)
        do {
            try await supervisor.shutdown()
            XCTFail("Quit should be rejected while a job is running")
        } catch is SupervisorLifecycleError {}
        XCTAssertEqual(supervisor.state, .running(["http://127.0.0.1:8123"]))
    }
}
