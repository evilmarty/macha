import Foundation
import XCTest
@testable import MachaCore

private actor AppTestGuest: SupervisorAppGuest {
    private var continuation: CheckedContinuation<Int32, any Error>?
    private var exitStatus: Int32?
    private(set) var stops = 0
    private let failStop: Bool

    init(failStop: Bool = false) { self.failStop = failStop }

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

final class SupervisorAppRuntimeTests: XCTestCase {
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
