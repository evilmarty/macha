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
            let factory = SupervisorAppVMFactory(
                store: store, snapshots: snapshots, kernel: kernel, initfs: initfs, runs: runs,
                output: Console(), errors: Console(), handler: { _ in .error(404, "Not found") },
                coreHandler: { _ in .error(404, "Not found") }, coreSocket: nil,
                selfInfo: { _ in .error(404, "Not found") }, report: { NSLog("%@", $0) }
            )
            let definition = try SupervisorAppDefinition(slug: "test_redis", configuration: [
                "version": "7.4-alpine", "arch": ["aarch64"], "image": "docker.io/library/redis",
                "options": ["enabled": true, "description": "longer options"]
            ])
            let preparedRuntime = SupervisorAppRuntime(
                registry: registry, data: data, launch: { try await factory.launch($0, data: $1) },
                resolve: { try await factory.resolve($0) }, report: { message in NSLog("%@", message) }
            )
            runtime = preparedRuntime
            try await preparedRuntime.activate()
            try await preparedRuntime.prepare(definition)
            let saved = try await registry.get("test_redis")
            let record = try XCTUnwrap(saved)
            XCTAssertEqual(record.imageDigest, image.digest)
            try await preparedRuntime.start(record.slug)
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
            try await preparedRuntime.suspend()
            try await preparedRuntime.activate()
            try await preparedRuntime.configure(record.slug, options: Data("{}".utf8))
            try await preparedRuntime.start(record.slug)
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
            let volume = directory.appendingPathComponent("data/test_redis/data.ext4")
            let reader = try EXT4.EXT4Reader(blockDevice: .init(volume.path))
            XCTAssertEqual(try reader.readFile(at: "/options.json"), Data("{}".utf8))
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
