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
    var storedApps: [InstalledApp] = []
    var appActions: [String] = []
    var failAppAction = false
    var report: (@Sendable (RuntimeEvent) -> Void)?

    func setFailStart() { failStart = true }
    func setBlockStart() { blockStart = true }
    func setFailOnCancellation() {
        blockStart = true
        failOnCancellation = true
    }
    func setDelayStop() { delayStop = true }
    func setStopRefusal(_ error: SupervisorLifecycleError) { stopRefusal = error }
    func setStoredApps(_ apps: [InstalledApp]) { storedApps = apps }
    func setFailAppAction(_ value: Bool) { failAppAction = value }
    func recordedAppActions() -> [String] { appActions }
    func counts() -> (Int, Int) { (starts, stops) }
    func isReadyToReport() -> Bool { report != nil }
    func failUnexpectedly() { report?(.failed("unexpected exit")) }
    func reportDiscoveryWarning() { report?(.discoveryWarning("Discovery unavailable")) }
    func reportWaiting() { report?(.progress("Waiting for Core to respond")) }
    func reportDownload(_ progress: Double) { report?(.downloadProgress("Downloading Core", progress)) }
    func reportOperationProgress(_ progress: [Double]) { report?(.operationProgress(progress)) }
    func reportBackupActivity(_ activity: CoreBackupActivity?) { report?(.coreBackupActivity(activity)) }
    func reportEndpoints(_ addresses: [String]) { report?(.endpoints(addresses)) }
    func reportInstalledApps(_ apps: [InstalledApp]) {
        storedApps = apps
        report?(.installedApps(apps))
    }

    func installedApps() async -> [InstalledApp] { storedApps }
    func startApp(_ slug: String) async throws {
        if failAppAction { throw TestFailure() }
        appActions.append("start:\(slug)")
    }
    func stopApp(_ slug: String) async throws {
        if failAppAction { throw TestFailure() }
        appActions.append("stop:\(slug)")
    }
    func restartApp(_ slug: String) async throws {
        if failAppAction { throw TestFailure() }
        appActions.append("restart:\(slug)")
    }

    func start(report: @escaping @Sendable (RuntimeEvent) -> Void) async throws -> [String] {
        starts += 1
        self.report = report
        if blockStart {
            do { try await Task.sleep(for: .seconds(60)) } catch {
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

    func testCoreImageDownloadReportsProgressOnlyWhenMissingFromImageStore() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try MachaRuntime(directory: directory)
        let imagesDirectory = directory.appendingPathComponent("images")
        let store = try ImageStore(path: imagesDirectory)
        let progress = RecordedProgress()

        do {
            _ = try await runtime.installedImage(store: store, reference: "", report: progress.record)
            XCTFail("An invalid image reference must fail")
        } catch {}
        XCTAssertEqual(progress.messages(), ["Downloading Home Assistant Core"])

        let legacyRecord = directory.appendingPathComponent("installed-image.plist")
        try Data("legacy".utf8).write(to: legacyRecord)
        let reference = "ghcr.io/home-assistant/home-assistant:test"
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let state: [String: [String: Any]] = [
            reference: [
                "digest": digest,
                "mediaType": "application/vnd.oci.image.index.v1+json",
                "size": 359,
            ]
        ]
        let stateData = try JSONSerialization.data(withJSONObject: state)
        try stateData.write(to: imagesDirectory.appendingPathComponent("state.json"))

        let cachedProgress = RecordedProgress()
        let image = try await runtime.installedImage(store: store, reference: reference, report: cachedProgress.record)
        XCTAssertEqual(image.reference, reference)
        XCTAssertEqual(image.digest, digest)
        XCTAssertEqual(cachedProgress.messages(), ["Preparing Home Assistant Core"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyRecord.path))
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

    func testInstalledAppsUpdatesViaEventsAndRefresh() async throws {
        let runtime = FakeRuntime()
        let initial = [InstalledApp(slug: "core_a", name: "App A", state: .stopped)]
        await runtime.setStoredApps(initial)
        let supervisor = Supervisor(runtime: runtime)
        var updates: [[InstalledApp]] = []
        supervisor.onAppsChange = { updates.append($0) }

        supervisor.refreshInstalledApps()
        try await waitUntil { supervisor.installedApps == initial }
        XCTAssertEqual(updates, [initial])

        supervisor.start()
        try await waitUntil { if case .running = supervisor.state { true } else { false } }

        let running = [InstalledApp(slug: "core_a", name: "App A", state: .running, hasIngress: true)]
        await runtime.reportInstalledApps(running)
        try await waitUntil { supervisor.installedApps == running }
        XCTAssertEqual(updates.last, running)

        let stopped = [InstalledApp(slug: "core_a", name: "App A", state: .stopped, hasIngress: true)]
        await runtime.setStoredApps(stopped)
        supervisor.stop()
        try await waitUntil { supervisor.state == .stopped }
        XCTAssertEqual(supervisor.installedApps, stopped)
    }

    func testAppLifecycleActionsForwardToRuntimeAndReportErrors() async throws {
        let runtime = FakeRuntime()
        let supervisor = Supervisor(runtime: runtime)
        var errors: [String] = []
        supervisor.onAppActionError = { errors.append($0) }

        supervisor.startApp("core_a")
        supervisor.stopApp("core_a")
        supervisor.restartApp("core_a")
        try await waitUntil { errors.isEmpty }
        for _ in 0..<200 {
            if await runtime.recordedAppActions().count == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let actions = await runtime.recordedAppActions()
        XCTAssertEqual(Set(actions), ["start:core_a", "stop:core_a", "restart:core_a"])

        await runtime.setFailAppAction(true)
        supervisor.stopApp("core_a")
        try await waitUntil { errors == ["test failure"] }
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

    func testOperationProgressPropagatesAndClearsOnStop() async throws {
        let runtime = FakeRuntime()
        let supervisor = Supervisor(runtime: runtime)
        var observed: [[Double]] = []
        supervisor.onProgressChange = { observed.append($0) }
        supervisor.start()
        try await waitUntil { if case .running = supervisor.state { true } else { false } }

        await runtime.reportOperationProgress([0.4])
        try await waitUntil { supervisor.activeProgress == [0.4] }
        XCTAssertEqual(observed, [[0.4]])

        await runtime.reportOperationProgress([])
        try await waitUntil { supervisor.activeProgress.isEmpty }
        XCTAssertEqual(observed, [[0.4], []])

        await runtime.reportOperationProgress([0.75])
        try await waitUntil { supervisor.activeProgress == [0.75] }
        supervisor.stop()
        try await waitUntil { supervisor.state == .stopped }
        XCTAssertTrue(supervisor.activeProgress.isEmpty)
    }

    func testCoreBackupActivityPropagatesMapsJobKindsAndClearsOnStopOrFailure() async throws {
        let runtime = FakeRuntime()
        let supervisor = Supervisor(runtime: runtime)
        var observed: [CoreBackupActivity?] = []
        supervisor.onCoreBackupActivityChange = { observed.append($0) }
        supervisor.start()
        try await waitUntil { if case .running = supervisor.state { true } else { false } }

        await runtime.reportBackupActivity(.backingUp(nil))
        try await waitUntil { supervisor.coreBackupActivity == .backingUp(nil) }
        await runtime.reportBackupActivity(.backingUp(0.4))
        try await waitUntil { supervisor.coreBackupActivity == .backingUp(0.4) }
        await runtime.reportBackupActivity(.restoring(0.8))
        try await waitUntil { supervisor.coreBackupActivity == .restoring(0.8) }
        await runtime.reportBackupActivity(nil)
        try await waitUntil { supervisor.coreBackupActivity == nil }
        XCTAssertEqual(observed, [.backingUp(nil), .backingUp(0.4), .restoring(0.8), nil])

        await runtime.reportBackupActivity(.backingUp(0.5))
        try await waitUntil { supervisor.coreBackupActivity == .backingUp(0.5) }
        await runtime.failUnexpectedly()
        try await waitUntil { if case .failed = supervisor.state { true } else { false } }
        XCTAssertNil(supervisor.coreBackupActivity)

        let now = Date()
        let backupJob = SupervisorJob(id: UUID(), kind: .backup, created: now, version: 1, state: .running)
        let restoreJob = SupervisorJob(id: UUID(), kind: .restore, created: now, version: 1, state: .running)
        var preUpdateBackup = SupervisorJob(id: UUID(), kind: .coreUpdate, created: now, version: 1, state: .running)
        preUpdateBackup.stage = "backup"
        var coreDownload = SupervisorJob(id: UUID(), kind: .coreUpdate, created: now, version: 1, state: .running)
        coreDownload.stage = "downloading"
        let appInstall = SupervisorJob(id: UUID(), kind: .appInstall, created: now, version: 1, state: .running)
        let finishedBackup = SupervisorJob(id: UUID(), kind: .backup, created: now, version: 1, state: .succeeded)

        XCTAssertEqual(MachaRuntime.backupActivity(for: backupJob, progress: 0.4), .backingUp(0.4))
        XCTAssertEqual(MachaRuntime.backupActivity(for: restoreJob, progress: nil), .restoring(nil))
        XCTAssertEqual(MachaRuntime.backupActivity(for: preUpdateBackup, progress: 0.7), .backingUp(0.7))
        XCTAssertNil(MachaRuntime.backupActivity(for: coreDownload, progress: 0.5))
        XCTAssertNil(MachaRuntime.backupActivity(for: appInstall, progress: 0.5))
        XCTAssertNil(MachaRuntime.backupActivity(for: finishedBackup, progress: 1.0))
    }
}
