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

    func testExistingSupervisedInstanceStartsWithSharedFolders() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACHA_SUPERVISED_TEST_DIR"] else {
            throw XCTSkip("Set MACHA_SUPERVISED_TEST_DIR to test an existing supervised installation.")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let runtime = try MachaRuntime(directory: directory, supervisedActivation: true, hostPortOverride: 18123)
        do {
            _ = try await runtime.start(report: { _ in })
            for name in ["share", "media"] {
                var isDirectory: ObjCBool = false
                XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path,
                                                             isDirectory: &isDirectory))
                XCTAssertTrue(isDirectory.boolValue)
            }
            try await Self.stopWhenAvailable(runtime)
        } catch {
            let original = error
            do { try await Self.stopWhenAvailable(runtime) }
            catch { throw RuntimeError.cleanup("\(original.localizedDescription); test cleanup failed: \(error.localizedDescription)") }
            throw original
        }
    }

    private static func stopWhenAvailable(_ runtime: MachaRuntime) async throws {
        for attempt in 0..<20 {
            do {
                try await runtime.stop()
                return
            } catch SupervisorLifecycleError.busy {
                if attempt == 19 { throw SupervisorLifecycleError.busy }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func testDisposableSupervisedInstanceMigratesAndRestarts() async throws {
        guard let parent = ProcessInfo.processInfo.environment["MACHA_APP_VM_TEST_DIR"],
              let assets = ProcessInfo.processInfo.environment["MACHA_SUPERVISED_ASSETS_DIR"] else {
            throw XCTSkip("Set MACHA_APP_VM_TEST_DIR and MACHA_SUPERVISED_ASSETS_DIR to run this test.")
        }
        let directory = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent("core-mapping-validation", isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var safeToRemove = true
        defer { if safeToRemove { try? FileManager.default.removeItem(at: directory) } }
        let assetDirectory = URL(fileURLWithPath: assets, isDirectory: true)
        for name in ["images", "snapshots", "vminit-0.60.1.ext4", "vmlinux-6.18.56-208-debug",
                     "installed-image.json"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/cp")
            process.arguments = ["-cR", assetDirectory.appendingPathComponent(name).path,
                                 directory.appendingPathComponent(name).path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RuntimeError.startup("Unable to copy test VM artifacts") }
        }
        guard try SupervisorSetup.prepare(directory: directory) == .initialize else {
            throw SupervisorSetupError.invalidState
        }
        try SupervisorSetup.prepareConfiguration(directory: directory)
        let storage = directory.appendingPathComponent("config/.storage")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let selection = #"{"version":1,"minor_version":9,"key":"backup","data":{"config":{"create_backup":{"agent_ids":["hassio.local"]}}}}"#
        try Data(selection.utf8).write(to: storage.appendingPathComponent("backup"))
        try SupervisorSetup.finish(directory: directory)

        let runtime = try MachaRuntime(directory: directory, supervisedActivation: true, hostPortOverride: 18123)
        safeToRemove = false
        do {
            _ = try await runtime.start(report: { _ in })
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("config/homeassistant/configuration.yaml").path))
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("config/homeassistant/.macha-ssl").path))
            try await Self.stopWhenAvailable(runtime)
            _ = try await runtime.start(report: { _ in })
            try await Self.stopWhenAvailable(runtime)
            try await Self.verifySeparatedBackupAndRestore(directory: directory)
            safeToRemove = true
        } catch {
            let original = error
            do {
                try await Self.stopWhenAvailable(runtime)
                let boot = try SupervisorGuestFence.currentBoot()
                let fence = SupervisorGuestFence(directory: directory, boot: boot)
                safeToRemove = try fence.inspect() == .clear
            } catch {
                throw RuntimeError.cleanup("\(original.localizedDescription); test cleanup failed: \(error.localizedDescription)")
            }
            throw original
        }
    }

    private static func verifySeparatedBackupAndRestore(directory: URL) async throws {
        let config = directory.appendingPathComponent("helper-config")
        let ssl = directory.appendingPathComponent("helper-ssl")
        let work = directory.appendingPathComponent("helper-backup/job/output")
        let parent = directory.appendingPathComponent("helper-restore")
        let candidate = parent.appendingPathComponent("candidate")
        for path in [config, ssl, work, candidate.appendingPathComponent("homeassistant"),
                     candidate.appendingPathComponent(".macha-ssl")] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try Data("default_config:\n".utf8).write(to: config.appendingPathComponent("configuration.yaml"))
        try Data("fixture certificate".utf8).write(to: ssl.appendingPathComponent("cert.pem"))
        let store = try ImageStore(path: directory.appendingPathComponent("images"))
        let reference = "ghcr.io/home-assistant/home-assistant@\(ArchiveHelper.supportedImageDigest)"
        let image = try await store.get(reference: reference)
        let snapshots = try SnapshotManager(path: directory.appendingPathComponent("snapshots"),
                                            capacityInBytes: 16 * 1024 * 1024 * 1024)
        let kernel = try await GuestArtifacts.kernel(in: directory)
        let initfs = try await GuestArtifacts.initFilesystem(store: store, directory: directory)
        let runs = directory.appendingPathComponent("runs")
        let boot = try SupervisorGuestFence.currentBoot()
        let fence = SupervisorGuestFence(directory: directory, boot: boot)
        try fence.begin()
        do {
            let request = try JSONSerialization.data(withJSONObject: [
                "name": "Mapping fixture", "slug": "12345678", "date": "2026-01-01T00:00:00+00:00",
                "extra": [:] as [String: String], "password": NSNull(),
                "include_database": false, "include_ssl": true
            ])
            try await IsolatedBackupHelper.run(
                .archive, image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
                runs: runs, workspace: work, source: config, sslSource: ssl,
                request: request, output: Console(), errors: Console()
            )
            let restore = Data(#"{"password":null,"restore_database":false,"restore_ssl":true,"separate_ssl":true}"#.utf8)
            try await IsolatedBackupHelper.run(
                .restore, image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
                runs: runs, workspace: candidate, source: work, sslSource: ssl,
                separateConfiguration: true, request: restore, output: Console(), errors: Console()
            )
            XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("homeassistant/configuration.yaml")),
                           Data("default_config:\n".utf8))
            XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent(".macha-ssl/cert.pem")),
                           Data("fixture certificate".utf8))
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: candidate.appendingPathComponent("homeassistant/.macha-ssl").path))
            try fence.clear(expectedBoot: boot)
        } catch {
            if case IsolatedBackupHelperError.cleanup = error { throw error }
            try fence.clear(expectedBoot: boot)
            throw error
        }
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
            try await Self.verifySharedFolders(directory: directory, runs: runs, image: image,
                                               snapshots: snapshots, kernel: kernel, initfs: initfs)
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

    private static func verifySharedFolders(directory: URL, runs: URL, image: Image,
                                            snapshots: SnapshotManager, kernel: Kernel, initfs: Mount) async throws {
        let media = try SupervisorSharedFolders.prepare(.media, in: directory)
        let share = try SupervisorSharedFolders.prepare(.share, in: directory)
        let publicConfigs = try SupervisorSharedFolders.prepare(.allAppConfigs, in: directory)
        let backups = directory.appendingPathComponent("backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let backupStore = try SupervisorBackupStorage(directory: backups)
        let backupJob = UUID()
        let backupWorkspace = try await backupStore.createWorkspace(job: backupJob, slug: "abcd1234")
        let backupFile = backupWorkspace.appendingPathComponent("output/archive.tar")
        try Data("backup fixture".utf8).write(to: backupFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupFile.path)
        try await backupStore.publish(job: backupJob, slug: "abcd1234")
        let archiveName = "abcd1234-\(backupJob.uuidString.lowercased()).tar"
        let ssl = directory.appendingPathComponent("config/.macha-ssl")
        try FileManager.default.createDirectory(at: ssl, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data("configuration".utf8).write(to: directory.appendingPathComponent("config/configuration.yaml"))
        try Data("private".utf8).write(to: ssl.appendingPathComponent("certificate.pem"))
        try SupervisorConfigurationLayout.migrate(directory: directory)
        try Data("fixture".utf8).write(to: media.appendingPathComponent("input"))
        let root = runs.appendingPathComponent("\(UUID().uuidString).ext4")
        let rootfs = try await snapshots.clone(image, to: root)
        let identifier = "macha-mount-test-\(UUID().uuidString.lowercased())"
        var config = LinuxContainer.Configuration()
        config.process.arguments = [
            "/bin/sh", "-c",
            #"test "$(cat /media/input)" = fixture || exit 1; if echo bad > /media/forbidden 2>/dev/null; then exit 2; fi; test "$(cat /config/configuration.yaml)" = configuration || exit 3; test ! -e /config/.macha-ssl || exit 4; if echo bad > /config/forbidden 2>/dev/null; then exit 5; fi; test "$(cat /backup/\#(archiveName))" = "backup fixture" || exit 6; if echo bad > /backup_ro/forbidden 2>/dev/null; then exit 7; fi; echo app > /backup/notes.txt; echo success > /homeassistant/result; echo success > /share/result; echo fixture > /ssl/result; echo public > /app_configs/result; echo own > /app-config/result"#
        ]
        config.process.stdout = Console()
        config.process.stderr = Console()
        config.useInit = false
        config.mounts.append(try SupervisorSharedFolders.mount(.init(folder: .media, readOnly: true), in: directory))
        config.mounts.append(try SupervisorSharedFolders.mount(.init(folder: .share, readOnly: false), in: directory))
        config.mounts.append(try SupervisorSharedFolders.mount(.init(folder: .ssl, readOnly: false), in: directory))
        config.mounts.append(try SupervisorSharedFolders.mount(.init(folder: .allAppConfigs, readOnly: false),
                                                                in: directory))
        config.mounts.append(try SupervisorSharedFolders.mount(.init(folder: .config, readOnly: true), in: directory))
        config.mounts.append(try SupervisorSharedFolders.mount(.init(folder: .homeAssistantConfig, readOnly: false),
                                                                in: directory))
        config.mounts.append(try SupervisorSharedFolders.mount(.init(folder: .backup, readOnly: false), in: directory))
        config.mounts.append(try SupervisorSharedFolders.mount(
            .init(folder: .backup, readOnly: true, path: "/backup_ro"), in: directory))
        config.mounts.append(try SupervisorSharedFolders.mount(
            .init(folder: .appConfig, readOnly: false, path: "/app-config"), in: directory, slug: "core_example"))
        let container = try LinuxContainer(identifier, rootfs: rootfs,
                                           vmm: VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfs),
                                           vm: VMResources(cpus: 2, memoryInBytes: 512 * 1024 * 1024 +
                                                           VMResources.guestMemoryOverhead),
                                           configuration: config)
        do {
            try await container.create()
            try await container.start()
            let result = try await container.wait(timeoutInSeconds: 30)
            XCTAssertEqual(result.exitCode, 0)
            try await container.stop()
            try FileManager.default.removeItem(at: root)
        } catch {
            let original = error
            do {
                try await container.stop()
                try FileManager.default.removeItem(at: root)
            } catch {
                throw RuntimeError.cleanup("\(original.localizedDescription); mount test cleanup failed: \(error.localizedDescription)")
            }
            throw original
        }
        XCTAssertEqual(try String(contentsOf: share.appendingPathComponent("result"), encoding: .utf8), "success\n")
        XCTAssertEqual(try String(contentsOf: ssl.appendingPathComponent("result"), encoding: .utf8), "fixture\n")
        XCTAssertEqual(try String(contentsOf: publicConfigs.appendingPathComponent("result"), encoding: .utf8), "public\n")
        XCTAssertEqual(try String(contentsOf: publicConfigs.appendingPathComponent("core_example/result"),
                                  encoding: .utf8), "own\n")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("config/homeassistant/result"),
                                  encoding: .utf8), "success\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: media.appendingPathComponent("forbidden").path))
        let backupSlugs = try await backupStore.slugs(location: .local)
        XCTAssertEqual(backupSlugs, ["abcd1234"])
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
