import Containerization
import ContainerizationEXT4
import Darwin
import Foundation
import XCTest
@testable import MachaCore

final class SupervisorAppVMIntegrationTests: XCTestCase {
    private struct Console: Writer {
        func write(_ data: Data) throws { try FileHandle.standardError.write(contentsOf: data) }
        func close() throws {}
    }

    func testRealGuestNetworkingAndPersistentData() async throws {
        guard let parent = ProcessInfo.processInfo.environment["MACHA_APP_VM_TEST_DIR"] else {
            throw XCTSkip("Set MACHA_APP_VM_TEST_DIR to run the signed VM integration test.")
        }
        let directory = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent("app-vm-validation", isDirectory: true)
        let cache = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent("app-vm-validation-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard mkdir(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let boot = try SupervisorGuestFence.currentBoot()
        let fence = SupervisorGuestFence(directory: directory, boot: boot)
        var fenced = false
        var runtime: SupervisorAppRuntime?
        do {
            try fence.begin()
            fenced = true
            let runs = directory.appendingPathComponent("runs")
            try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let store = try ImageStore(path: cache.appendingPathComponent("images"))
            let kernel = try await GuestArtifacts.kernel(in: cache)
            let initfs = try await GuestArtifacts.initFilesystem(store: store, directory: cache)
            let reference = "docker.io/library/redis:7.4-alpine"
            let image: Image
            if let cached = try await store.getOrNil(reference: reference) {
                image = cached
            } else {
                image = try await store.pull(reference: reference, platform: .current)
            }
            let snapshots = try SnapshotManager(path: cache.appendingPathComponent("snapshots"),
                                                capacityInBytes: 4 * 1024 * 1024 * 1024)
            let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("state"))
            let data = try SupervisorAppData(directory: directory.appendingPathComponent("data"))
            let appLogs = try SupervisorAppLogs(directory: directory.appendingPathComponent("app-logs"))
            let supervisorLog = try SupervisorLog(directory: directory.appendingPathComponent("logs"))
            let jobsDirectory = directory.appendingPathComponent("jobs")
            try FileManager.default.createDirectory(at: jobsDirectory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let jobs = try SupervisorJobs(directory: jobsDirectory)
            let appJobs = SupervisorAppJobs(jobs: jobs, notify: { _ in }, report: { message in
                do { try supervisorLog.record(message) }
                catch { NSLog("Unable to record VM integration job log") }
            })
            let fixture = directory.appendingPathComponent("fixture")
            let redis = fixture.appendingPathComponent("redis")
            try FileManager.default.createDirectory(at: redis, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: fixture.appendingPathComponent(".git"),
                                                    withIntermediateDirectories: false)
            try Data("""
            name: Redis
            slug: redis
            version: "7.4-alpine"
            arch: [aarch64]
            image: docker.io/library/redis
            options:
              enabled: true
              description: longer options
            schema:
              enabled: bool?
              description: str?
            """.utf8).write(to: redis.appendingPathComponent("config.yaml"))
            let apps = try SupervisorAppsEndpoint(directory: directory.appendingPathComponent("catalog")) { arguments in
                if arguments.first == "clone", let destination = arguments.last {
                    try FileManager.default.copyItem(at: fixture, to: URL(fileURLWithPath: destination))
                }
            }
            let factory = SupervisorAppVMFactory(
                store: store, snapshots: snapshots, kernel: kernel, initfs: initfs, runs: runs,
                output: Console(), errors: Console(), appLogs: appLogs, handler: { _ in .error(404, "Not found") },
                coreHandler: { _ in .error(404, "Not found") }, coreSocket: nil,
                selfInfo: { record in await apps.selfInfo(for: record) }, report: { NSLog("%@", $0) }
            )
            let preparedRuntime = SupervisorAppRuntime(
                registry: registry, data: data, launch: { try await factory.launch($0, data: $1) },
                resolve: { try await factory.resolve($0) }, report: { message in
                    do { try supervisorLog.record(message) }
                    catch { NSLog("Unable to record VM integration runtime log") }
                }
            )
            runtime = preparedRuntime
            await apps.attach(runtime: preparedRuntime, jobs: appJobs, logs: appLogs)
            try await preparedRuntime.activate()
            try await Self.perform(apps, "/store/addons/core_redis/install")
            let saved = try await registry.get("core_redis")
            let record = try XCTUnwrap(saved)
            XCTAssertEqual(record.imageDigest, image.digest)
            try await Self.perform(apps, "/addons/core_redis/start")
            let address = try await preparedRuntime.address(record.slug)
            var reply = ""
            for _ in 0..<45 {
                if try await registry.get(record.slug)?.state == .interrupted {
                    throw RuntimeError.startup("Redis guest exited before responding")
                }
                reply = try await Self.redisRequest(address: address, commands:
                    "*1\r\n$4\r\nPING\r\n*3\r\n$3\r\nSET\r\n$4\r\ntest\r\n$5\r\nvalue\r\n*1\r\n$4\r\nSAVE\r\n")
                if reply.contains("+PONG") && reply.components(separatedBy: "+OK").count >= 3 { break }
                try await Task.sleep(for: .seconds(1))
            }
            XCTAssertTrue(reply.contains("+PONG"), "Redis guest did not respond")
            XCTAssertGreaterThanOrEqual(reply.components(separatedBy: "+OK").count, 3, "Redis did not save data")
            try await Self.perform(apps, "/addons/core_redis/stop")
            try await Self.perform(apps, "/addons/core_redis/options", body: #"{"options":{}}"#)
            try await Self.perform(apps, "/addons/core_redis/start")
            let restartedAddress = try await preparedRuntime.address(record.slug)
            var restored = ""
            for _ in 0..<45 {
                if try await registry.get(record.slug)?.state == .interrupted {
                    throw RuntimeError.startup("Redis guest exited before restoring data")
                }
                restored = try await Self.redisRequest(address: restartedAddress,
                                                       commands: "*2\r\n$3\r\nGET\r\n$4\r\ntest\r\n")
                if restored.contains("$5\r\nvalue\r\n") { break }
                try await Task.sleep(for: .seconds(1))
            }
            XCTAssertTrue(restored.contains("$5\r\nvalue\r\n"), "Redis data did not survive restart")
            try await preparedRuntime.suspend()
            let volume = directory.appendingPathComponent("data/core_redis/data.ext4")
            let reader = try EXT4.EXT4Reader(blockDevice: .init(volume.path))
            XCTAssertEqual(try reader.readFile(at: "/options.json"), Data("{}".utf8))
            let appLog = try await appLogs.store(for: record.slug)
            XCTAssertTrue(try appLog.read().contains("Ready to accept connections"))
            XCTAssertTrue(try supervisorLog.read().contains("App core_redis start completed."))
            try fence.clear(expectedBoot: boot)
            fenced = false
            try FileManager.default.removeItem(at: directory)
        } catch {
            let original = error
            do {
                try await runtime?.suspend()
                if fenced { try fence.clear(expectedBoot: boot) }
                try FileManager.default.removeItem(at: directory)
            } catch {
                throw RuntimeError.cleanup("\(original.localizedDescription); VM test cleanup failed: \(error.localizedDescription)")
            }
            throw original
        }
    }

    private static func perform(_ apps: SupervisorAppsEndpoint, _ path: String, body: String = "") async throws {
        let response = await apps.response(to: SupervisorHTTPRequest(
            method: "POST", target: path, range: nil, body: Data(body.utf8)
        ))
        guard response.status == 200 else {
            throw RuntimeError.startup("VM integration request \(path) failed with HTTP \(response.status)")
        }
    }

    private static func redisRequest(address: String, commands: String) async throws -> String {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            process.arguments = ["-w", "2", address, "6379"]
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data(commands.utf8))
            try input.fileHandleForWriting.close()
            let result = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: result, as: UTF8.self)
        }.value
    }
}
