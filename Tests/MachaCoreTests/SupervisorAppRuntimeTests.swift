import Foundation
import XCTest
@testable import MachaCore

private actor AppTestGuest: SupervisorAppGuest {
    private var continuation: CheckedContinuation<Int32, any Error>?
    private var exitStatus: Int32?
    private(set) var stops = 0
    private let failStop: Bool

    init(failStop: Bool = false) { self.failStop = failStop }

    func create() async throws {}
    func start() async throws {}

    func wait() async throws -> Int32 {
        if let exitStatus { return exitStatus }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func stop(graceful: Bool) async throws {
        stops += 1
        if failStop { throw CocoaError(.fileWriteUnknown) }
        exit(0)
    }

    func address() async throws -> String { "192.0.2.2" }

    func exit(_ status: Int32) {
        exitStatus = status
        continuation?.resume(returning: status)
        continuation = nil
    }
}

private actor AppLaunchGate {
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func launch(_ guest: AppTestGuest) async -> AppTestGuest {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
        return guest
    }

    func waitForLaunch() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor AppLaunchSequence {
    private var guests: [AppTestGuest]

    init(_ guests: [AppTestGuest]) { self.guests = guests }

    func next() throws -> AppTestGuest {
        guard !guests.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return guests.removeFirst()
    }
}

private actor AppResolutionGate {
    private var entered = false
    private var entry: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    func resolve() async throws -> String {
        entered = true
        entry?.resume()
        entry = nil
        await withCheckedContinuation { completion = $0 }
        throw CocoaError(.fileReadUnknown)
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

private final class AppReports: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func append(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        messages.append(message)
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }
}

private final class LockedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String]
    init(_ values: [String]) { self.values = values }
    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        return values.removeFirst()
    }
}

private actor AppStatsTestGuest: SupervisorAppGuest {
    let statsValue: SupervisorAppStats
    private var continuation: CheckedContinuation<Int32, any Error>?
    private var finished = false

    init(statsValue: SupervisorAppStats) { self.statsValue = statsValue }
    func create() async throws {}
    func start() async throws {}
    func wait() async throws -> Int32 {
        if finished { return 0 }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func stop(graceful: Bool) async throws {
        finished = true
        continuation?.resume(returning: 0)
        continuation = nil
    }
    func address() async throws -> String { "192.0.2.1" }
    func stats() async throws -> SupervisorAppStats { statsValue }
}

final class SupervisorAppRuntimeTests: XCTestCase {
    func testLaunchFailureMarksAppInterruptedAndBlocksUntilReconciled() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        try await registry.register(app())
        let runtime = SupervisorAppRuntime(
            registry: registry,
            data: data,
            launch: { _, _ in throw SupervisorAppRuntimeError.cleanup("launch failed") },
            resolve: { _ in "sha256:" + String(repeating: "a", count: 64) },
            report: { _ in }
        )
        try await runtime.activate()

        do {
            try await runtime.start("core_example")
            XCTFail("Launch failure should be returned")
        } catch SupervisorAppRuntimeError.cleanup {}

        let saved = try await registry.get("core_example")
        XCTAssertEqual(saved?.state, .interrupted)
        do {
            try await runtime.activate()
            XCTFail("Cleanup failure should keep the runtime unavailable")
        } catch SupervisorAppRuntimeError.unavailable {}
    }

    func testExitDuringFailedUpdateIsStillReconciled() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let guest = AppTestGuest()
        let gate = AppResolutionGate()
        let runtime = SupervisorAppRuntime(
            registry: registry, data: data, launch: { _, _ in guest },
            resolve: { _ in try await gate.resolve() }, report: { _ in }
        )
        try await registry.register(app())
        try await runtime.activate()
        try await runtime.start("core_example")
        let definition = try SupervisorAppDefinition(slug: "core_example", configuration: [
            "version": "2", "arch": ["aarch64"], "image": "ghcr.io/example/app"
        ])
        let update = Task { try await runtime.update(definition) }
        await gate.wait()
        await guest.exit(7)
        try await Task.sleep(for: .milliseconds(50))
        await gate.release()
        do {
            try await update.value
            XCTFail("Expected update failure")
        } catch is CocoaError {}
        for _ in 0..<100 {
            if try await registry.get("core_example")?.state == .interrupted { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let saved = try await registry.get("core_example")
        XCTAssertEqual(saved?.state, .interrupted)
        let stops = await guest.stops
        XCTAssertEqual(stops, 1)
        try await runtime.suspend()
    }

    func testFailedImageResolutionKeepsExistingGuestRunning() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let guest = AppTestGuest()
        let runtime = SupervisorAppRuntime(
            registry: registry, data: data, launch: { _, _ in guest },
            resolve: { _ in throw CocoaError(.fileReadUnknown) }, report: { _ in }
        )
        try await registry.register(app())
        try await runtime.activate()
        try await runtime.start("core_example")
        let definition = try SupervisorAppDefinition(slug: "core_example", configuration: [
            "version": "2", "arch": ["aarch64"], "image": "ghcr.io/example/app"
        ])
        do {
            try await runtime.update(definition)
            XCTFail("The update should fail")
        } catch is CocoaError {}
        let saved = try await registry.get("core_example")
        XCTAssertEqual(saved?.state, .running)
        XCTAssertEqual(saved?.version, "1")
        let stops = await guest.stops
        XCTAssertEqual(stops, 0)
        try await runtime.suspend()
    }

    func testUpdatePreservesOptionsAndRemovalStopsApp() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let definition = try SupervisorAppDefinition(slug: "core_example", configuration: [
            "version": "2", "arch": ["aarch64"], "image": "ghcr.io/example/app"
        ])
        let first = AppTestGuest()
        let second = AppTestGuest()
        let launches = AppLaunchSequence([first, second])
        let runtime = SupervisorAppRuntime(
            registry: registry, data: data, launch: { _, _ in try await launches.next() },
            resolve: { _ in "sha256:" + String(repeating: "b", count: 64) }, report: { _ in }
        )
        try await registry.register(app())
        try await runtime.activate()
        let options = Data(#"{"setting":"preserved"}"#.utf8)
        try await runtime.configure("core_example", options: options)
        try await runtime.start("core_example")
        try await runtime.update(definition)
        let updated = try await registry.get("core_example")
        XCTAssertEqual(updated?.version, "2")
        XCTAssertEqual(updated?.options, options)
        XCTAssertEqual(updated?.state, .running)
        let firstStops = await first.stops
        XCTAssertEqual(firstStops, 1)
        try await runtime.remove("core_example")
        let removed = try await registry.get("core_example")
        XCTAssertNil(removed)
        let secondStops = await second.stops
        XCTAssertEqual(secondStops, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("data/core_example").path))
        try await runtime.suspend()
    }

    func testLifecycleReportsOutcomesWithoutOptionsOrInvalidSlug() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let reports = AppReports()
        let guest = AppTestGuest()
        try await registry.register(app())
        let runtime = SupervisorAppRuntime(registry: registry, data: data, launch: { _, _ in guest },
                                           report: { reports.append($0) })
        try await runtime.activate()
        try await runtime.configure("core_example", options: Data(#"{"password":"secret-value"}"#.utf8))
        try await runtime.start("core_example")
        try await runtime.stop("core_example")
        do {
            try await runtime.start("invalid\nsecret-value")
            XCTFail("Invalid app should fail")
        } catch SupervisorAppRegistryError.notFound {}
        let messages = reports.snapshot()
        XCTAssertTrue(messages.contains("App core_example configuration completed."))
        XCTAssertTrue(messages.contains("App core_example start completed."))
        XCTAssertTrue(messages.contains("App core_example stop completed."))
        XCTAssertTrue(messages.contains("App <invalid> start failed."))
        XCTAssertFalse(messages.joined().contains("secret-value"))
        try await runtime.suspend()
    }

    func testSuspendDrainsAnInFlightLaunch() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let guest = AppTestGuest()
        let gate = AppLaunchGate()
        try await registry.register(app())
        let runtime = SupervisorAppRuntime(registry: registry, data: data, launch: { _, _ in
            await gate.launch(guest)
        }, report: { _ in })
        try await runtime.activate()
        let start = Task { try await runtime.start("core_example") }
        await gate.waitForLaunch()
        let suspend = Task { try await runtime.suspend() }
        var rejected = false
        for _ in 0..<100 {
            do { try await runtime.start("other") }
            catch SupervisorAppRuntimeError.unavailable { rejected = true; break }
            catch SupervisorAppRegistryError.notFound { await Task.yield(); continue }
            XCTFail("Unexpected runtime state")
            break
        }
        XCTAssertTrue(rejected, "Suspension did not reject new starts")
        await gate.release()
        try await start.value
        try await suspend.value
        let stopped = try await registry.get("core_example")
        XCTAssertEqual(stopped?.state, .stopped)
        let stops = await guest.stops
        XCTAssertEqual(stops, 1)
    }

    func testPrepareRegistersResolvedDefinitionAndRejectsDuplicate() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let definition = try SupervisorAppDefinition(slug: "core_example", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"
        ])
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let runtime = SupervisorAppRuntime(registry: registry, data: data, launch: { _, _ in AppTestGuest() },
                                           resolve: { _ in digest }, report: { _ in })
        try await runtime.activate()
        try await runtime.prepare(definition)
        let saved = try await registry.get(definition.slug)
        XCTAssertEqual(saved?.imageDigest, digest)
        XCTAssertEqual(saved?.state, .stopped)
        let options = Data(#"{"enabled":true}"#.utf8)
        try await runtime.configure(definition.slug, options: options)
        let configured = try await registry.get(definition.slug)
        XCTAssertEqual(configured?.options, options)
        do {
            try await runtime.prepare(definition)
            XCTFail("Duplicate preparation should fail")
        } catch SupervisorAppRegistryError.duplicate {}
        try await runtime.suspend()
    }

    func testStartAndStopPersistStateAndKeepData() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let guest = AppTestGuest()
        let record = app()
        try await registry.register(record)
        let runtime = SupervisorAppRuntime(registry: registry, data: data, launch: { _, _ in guest }, report: { _ in })
        try await runtime.activate()
        try await runtime.start(record.slug)
        let running = try await registry.get(record.slug)
        XCTAssertEqual(running?.state, .running)
        try await runtime.stop(record.slug)
        let stopped = try await registry.get(record.slug)
        XCTAssertEqual(stopped?.state, .stopped)
        let stops = await guest.stops
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("data/core_example/options.json")),
                       record.options)
        try await runtime.suspend()
    }

    func testLaunchFailureMarksAppInterrupted() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        try await registry.register(app())
        let runtime = SupervisorAppRuntime(registry: registry, data: data, launch: { _, _ in
            throw CocoaError(.fileReadUnknown)
        }, report: { _ in })
        try await runtime.activate()
        do {
            try await runtime.start("core_example")
            XCTFail("Launch should fail")
        } catch is CocoaError {}
        let record = try await registry.get("core_example")
        XCTAssertEqual(record?.state, .interrupted)
        try await runtime.suspend()
    }

    func testRebuildPreservesProtectedAndSystemOptionsAndStatsReflectState() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let definition = try SupervisorAppDefinition(slug: "core_example", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app"
        ])
        let firstDigest = "sha256:" + String(repeating: "a", count: 64)
        let secondDigest = "sha256:" + String(repeating: "b", count: 64)
        let digests = LockedBox([firstDigest, secondDigest])
        let sampleStats = SupervisorAppStats(
            cpuPercent: 12.5, memoryUsage: 1024, memoryLimit: 4096, memoryPercent: 25.0,
            networkRx: 100, networkTx: 200, blkRead: 300, blkWrite: 400
        )
        let runtime = SupervisorAppRuntime(
            registry: registry, data: data,
            launch: { _, _ in AppStatsTestGuest(statsValue: sampleStats) },
            resolve: { _ in digests.next() },
            report: { _ in }
        )
        try await runtime.activate()
        try await runtime.prepare(definition)
        try await runtime.setProtected(false, for: definition.slug)
        try await runtime.setSystemOptions(systemManaged: true, configEntry: "cfg-1", for: definition.slug)

        let stoppedStats = try await runtime.stats(definition.slug)
        XCTAssertEqual(stoppedStats, .zero)

        try await runtime.start(definition.slug)
        let runningStats = try await runtime.stats(definition.slug)
        XCTAssertEqual(runningStats, sampleStats)

        try await runtime.rebuild(definition)
        let rebuilt = try await registry.get(definition.slug)
        XCTAssertEqual(rebuilt?.state, .running)
        XCTAssertEqual(rebuilt?.imageDigest, secondDigest)
        XCTAssertEqual(rebuilt?.protected, false)
        XCTAssertEqual(rebuilt?.systemManaged, true)
        XCTAssertEqual(rebuilt?.systemManagedConfigEntry, "cfg-1")
        try await runtime.suspend()
    }

    func testCleanupFailureBlocksShutdownAndSubsequentStarts() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        try await registry.register(app())
        let guest = AppTestGuest(failStop: true)
        let runtime = SupervisorAppRuntime(registry: registry, data: data, launch: { _, _ in guest }, report: { _ in })
        try await runtime.activate()
        try await runtime.start("core_example")
        do {
            try await runtime.stop("core_example")
            XCTFail("Cleanup should fail")
        } catch SupervisorAppRuntimeError.cleanup {}
        do {
            try await runtime.suspend()
            XCTFail("Unsafe shutdown should fail")
        } catch SupervisorAppRuntimeError.cleanup {}
        do {
            try await runtime.activate()
            XCTFail("Runtime must remain unavailable")
        } catch SupervisorAppRuntimeError.unavailable {}
    }

    func testUnexpectedExitCleansUpAndMarksInterrupted() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        try await registry.register(app())
        let guest = AppTestGuest()
        let runtime = SupervisorAppRuntime(registry: registry, data: data, launch: { _, _ in guest }, report: { _ in })
        try await runtime.activate()
        try await runtime.start("core_example")
        await guest.exit(7)
        for _ in 0..<100 {
            if try await registry.get("core_example")?.state == .interrupted { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let record = try await registry.get("core_example")
        XCTAssertEqual(record?.state, .interrupted)
        let stops = await guest.stops
        XCTAssertEqual(stops, 1)
        try await runtime.suspend()
    }

    func testStartAutoBootAppsStartsOnlyAutoBootApps() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let autoApp = SupervisorAppRecord(slug: "core_auto", image: "ghcr.io/example/app:1",
                                          imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                          version: "1", options: Data("{}".utf8),
                                          boot: .auto, bootConfig: .auto, state: .stopped)
        let manualApp = SupervisorAppRecord(slug: "core_manual", image: "ghcr.io/example/app:1",
                                            imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                            version: "1", options: Data("{}".utf8),
                                            boot: .manual, bootConfig: .manual, state: .stopped)
        try await registry.register(autoApp)
        try await registry.register(manualApp)
        let runtime = SupervisorAppRuntime(registry: registry, data: data,
                                           launch: { _, _ in AppTestGuest() }, report: { _ in })
        try await runtime.activate()
        await runtime.startAutoBootApps()
        let autoState = try await registry.get("core_auto")?.state
        let manualState = try await registry.get("core_manual")?.state
        XCTAssertEqual(autoState, .running)
        XCTAssertEqual(manualState, .stopped)
        try await runtime.suspend()
    }

    func testWatchdogRestartsOnUnexpectedExitWithRetryCap() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let record = SupervisorAppRecord(slug: "core_example", image: "ghcr.io/example/app:1",
                                         imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                         version: "1", options: Data("{}".utf8),
                                         watchdog: true, state: .stopped)
        try await registry.register(record)
        let guests = LockedGuestList()
        let runtime = SupervisorAppRuntime(
            registry: registry, data: data,
            launch: { _, _ in
                let g = AppTestGuest()
                guests.append(g)
                return g
            },
            report: { _ in },
            watchdogRestartDelay: .milliseconds(20),
            watchdogMaxRetries: 2
        )
        try await runtime.activate()
        try await runtime.start("core_example")
        XCTAssertEqual(guests.count, 1)

        // First crash -> watchdog restarts (launch #2)
        await guests.last?.exit(1)
        for _ in 0..<100 where guests.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(guests.count, 2)

        // Second crash -> watchdog restarts (launch #3)
        await guests.last?.exit(1)
        for _ in 0..<100 where guests.count < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(guests.count, 3)

        // Third crash -> exceeds watchdogMaxRetries (2), should stay interrupted
        await guests.last?.exit(1)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(guests.count, 3)
        let finalState = try await registry.get("core_example")?.state
        XCTAssertEqual(finalState, .interrupted)
        try await runtime.suspend()
    }

    func testWatchdogHealthcheckRestartsAfterThresholdFailures() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let record = SupervisorAppRecord(slug: "core_example", image: "ghcr.io/example/app:1",
                                         imageDigest: "sha256:" + String(repeating: "a", count: 64),
                                         version: "1", options: Data("{}".utf8),
                                         watchdog: true, watchdogURL: "http://[HOST]:[PORT:8099]/health",
                                         state: .stopped)
        try await registry.register(record)
        let guests = LockedGuestList()
        let probedURLs = LockedURLBox()
        let runtime = SupervisorAppRuntime(
            registry: registry, data: data,
            launch: { _, _ in
                let g = AppTestGuest()
                guests.append(g)
                return g
            },
            report: { _ in },
            watchdogProbe: { url in
                probedURLs.append(url)
                return false
            },
            watchdogInterval: .milliseconds(15),
            watchdogMaxRetries: 1,
            watchdogFailureThreshold: 2
        )
        try await runtime.activate()
        try await runtime.start("core_example")
        for _ in 0..<100 where guests.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(guests.count, 2)
        let urls = probedURLs.all()
        XCTAssertTrue(urls.contains(URL(string: "http://192.0.2.2:8099/health")!))
        try await runtime.suspend()
    }

    func testDynamicIngressPortAvoidsCollisionsAndPreservesAcrossUpdate() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let runtime = SupervisorAppRuntime(
            registry: registry, data: data,
            launch: { _, _ in AppTestGuest() },
            resolve: { _ in digest },
            report: { _ in }
        )
        try await runtime.activate()
        let first = try SupervisorAppDefinition(slug: "core_first", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/first",
            "ingress": true, "ingress_port": 0
        ])
        let second = try SupervisorAppDefinition(slug: "core_second", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/second",
            "ingress": true, "ingress_port": 0
        ])
        try await runtime.prepare(first)
        try await runtime.prepare(second)
        let firstRecord = try await registry.get("core_first")
        let secondRecord = try await registry.get("core_second")
        let firstPort = try XCTUnwrap(firstRecord?.ingress?.port)
        let secondPort = try XCTUnwrap(secondRecord?.ingress?.port)
        XCTAssertTrue(SupervisorAppIngress.dynamicPortRange.contains(firstPort))
        XCTAssertTrue(SupervisorAppIngress.dynamicPortRange.contains(secondPort))
        XCTAssertNotEqual(firstPort, secondPort)

        let firstV2 = try SupervisorAppDefinition(slug: "core_first", configuration: [
            "version": "2", "arch": ["aarch64"], "image": "ghcr.io/example/first",
            "ingress": true, "ingress_port": 0
        ])
        try await runtime.update(firstV2)
        let updatedFirstRecord = try await registry.get("core_first")
        let preservedPort = try XCTUnwrap(updatedFirstRecord?.ingress?.port)
        XCTAssertEqual(preservedPort, firstPort)
        try await runtime.suspend()
    }

    private func app() -> SupervisorAppRecord {
        SupervisorAppRecord(slug: "core_example", image: "ghcr.io/example/app:1",
                            imageDigest: "sha256:" + String(repeating: "a", count: 64), version: "1",
                            options: Data("{}".utf8), state: .stopped)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }
}

private final class LockedGuestList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AppTestGuest] = []

    func append(_ guest: AppTestGuest) {
        lock.lock()
        items.append(guest)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }

    var last: AppTestGuest? {
        lock.lock()
        defer { lock.unlock() }
        return items.last
    }
}

private final class LockedURLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        items.append(url)
        lock.unlock()
    }

    func all() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
