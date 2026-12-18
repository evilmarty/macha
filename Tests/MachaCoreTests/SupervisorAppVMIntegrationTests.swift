import Containerization
import ContainerizationEXT4
import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import XCTest
@testable import MachaCore

final class SupervisorAppVMIntegrationTests: XCTestCase {
    private struct Console: Writer {
        func write(_ data: Data) throws { try FileHandle.standardError.write(contentsOf: data) }
        func close() throws {}
    }

    func testFreshSupervisedBootstrap() async throws {
        guard let parent = ProcessInfo.processInfo.environment["MACHA_FRESH_BOOT_TEST_DIR"] else {
            throw XCTSkip("Set MACHA_FRESH_BOOT_TEST_DIR to a disposable empty installation directory.")
        }
        let directory = URL(fileURLWithPath: parent, isDirectory: true)
        let runtime = try MachaRuntime(directory: directory, supervisedActivation: true, hostPortOverride: 18123)
        guard try SupervisorSetup.prepare(directory: directory) == .initialize else {
            throw RuntimeError.startup("The first-boot test requires a fresh installation directory.")
        }
        do {
            _ = try await runtime.start(report: { _ in })
            XCTAssertEqual(try SupervisorSetup.prepare(directory: directory), .ready)
            try await Self.stopWhenAvailable(runtime)
        } catch {
            let original = error
            do { try await Self.stopWhenAvailable(runtime) }
            catch { throw RuntimeError.cleanup("\(original.localizedDescription); test cleanup failed: \(error.localizedDescription)") }
            throw original
        }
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
        try await Self.runDisposableSupervisedInstance(example: false)
    }

    func testDisposableBackupValidationAndRestore() async throws {
        guard let parent = ProcessInfo.processInfo.environment["MACHA_APP_VM_TEST_DIR"],
              let assets = ProcessInfo.processInfo.environment["MACHA_SUPERVISED_ASSETS_DIR"] else {
            throw XCTSkip("Set MACHA_APP_VM_TEST_DIR and MACHA_SUPERVISED_ASSETS_DIR to run this test.")
        }
        let directory = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent("backup-validation", isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var safeToRemove = true
        defer { if safeToRemove { try? FileManager.default.removeItem(at: directory) } }
        try Self.copyDisposableAssets(from: URL(fileURLWithPath: assets, isDirectory: true), to: directory)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("runs"),
                                                withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        safeToRemove = false
        do {
            try await Self.verifySeparatedBackupAndRestore(directory: directory)
            safeToRemove = true
        } catch {
            let fence = SupervisorGuestFence(directory: directory, boot: try SupervisorGuestFence.currentBoot())
            safeToRemove = try fence.inspect() == .clear
            throw error
        }
    }

    func testDisposableSupervisedBackupLifecycle() async throws {
        guard let parent = ProcessInfo.processInfo.environment["MACHA_APP_VM_TEST_DIR"],
              let assets = ProcessInfo.processInfo.environment["MACHA_SUPERVISED_ASSETS_DIR"] else {
            throw XCTSkip("Set MACHA_APP_VM_TEST_DIR and MACHA_SUPERVISED_ASSETS_DIR to run this test.")
        }
        let directory = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent("backup-lifecycle", isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var safeToRemove = true
        defer { if safeToRemove { try? FileManager.default.removeItem(at: directory) } }
        try Self.copyDisposableAssets(from: URL(fileURLWithPath: assets, isDirectory: true), to: directory)
        guard try SupervisorSetup.prepare(directory: directory) == .initialize else {
            throw SupervisorSetupError.invalidState
        }
        try SupervisorSetup.prepareConfiguration(directory: directory)
        let storage = directory.appendingPathComponent("config/.storage")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let selection = """
        {"version":1,"minor_version":9,"key":"backup","data":{"backups":[],"config":{
          "agents":{},"automatic_backups_configured":false,
          "create_backup":{"agent_ids":["hassio.local"],"include_addons":null,"include_all_addons":false,
                           "include_database":true,"include_folders":null,"name":null,"password":null},
          "last_attempted_automatic_backup":null,"last_completed_automatic_backup":null,
          "last_completed_automatic_backup_size":null,"retention":{"copies":null,"days":null},
          "schedule":{"days":[],"recurrence":"never","time":null}
        }}}
        """
        try Data(selection.utf8).write(to: storage.appendingPathComponent("backup"))
        try SupervisorSetup.finish(directory: directory)
        let runtime = try MachaRuntime(directory: directory, supervisedActivation: true, hostPortOverride: 18123)
        safeToRemove = false
        do {
            _ = try await runtime.start(report: { _ in })
            var ready = false
            for _ in 0..<90 {
                if let (_, response) = try? await URLSession.shared.data(
                    from: URL(string: "http://127.0.0.1:18123/api/onboarding")!
                ), (response as? HTTPURLResponse)?.statusCode == 200 {
                    ready = true
                    break
                }
                try await Task.sleep(for: .seconds(1))
            }
            guard ready else { throw RuntimeError.startup("Disposable Core did not become ready") }
            let router = try await runtime.supervisorRouterForTesting()
            _ = try await CoreSupervisorControl.run(
                socket: runtime.supervisorCoreSocketForTesting(), imageDigest: ArchiveHelper.supportedImageDigest,
                request: Data(#"{"operation":"wait_running"}"#.utf8), timeoutSeconds: 180)
            let body = Data("""
            {"name":"Fixture","password":"fixture-password","compressed":true,"background":true,
             "homeassistant":true,"folders":["ssl"],"location":[".local"]}
            """.utf8)
            let started = await router.response(to: SupervisorHTTPRequest(
                method: "POST", target: "/backups/new/partial", range: nil, body: body))
            guard started.status == 200, case .data(let startedData) = started.body,
                  let envelope = try JSONSerialization.jsonObject(with: startedData) as? [String: Any],
                  let values = envelope["data"] as? [String: Any], let id = values["job_id"] as? String else {
                throw RuntimeError.startup("Backup job could not be started")
            }
            var finished: [String: Any]?
            for _ in 0..<120 {
                let result = await router.response(to: SupervisorHTTPRequest(
                    method: "GET", target: "/jobs/" + id.replacingOccurrences(of: "-", with: ""),
                    range: nil, body: Data()))
                if case .data(let bytes) = result.body,
                   let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                   let job = envelope["data"] as? [String: Any], job["done"] as? Bool == true {
                    finished = job
                    break
                }
                try await Task.sleep(for: .seconds(1))
            }
            let job = try XCTUnwrap(finished)
            XCTAssertEqual((job["errors"] as? [Any])?.count, 0)
            let slug = try XCTUnwrap(job["reference"] as? String)
            let listing = await router.response(to: SupervisorHTTPRequest(
                method: "GET", target: "/backups/\(slug)/info", range: nil, body: Data()))
            XCTAssertEqual(listing.status, 200)
            try await Self.stopWhenAvailable(runtime)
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

    func testExampleRepositoryAndAppLifecycle() async throws {
        guard ProcessInfo.processInfo.environment["MACHA_EXAMPLE_VM_TEST"] == "1" else {
            throw XCTSkip("Set MACHA_EXAMPLE_VM_TEST=1 to test the real example repository and app.")
        }
        try await Self.runDisposableSupervisedInstance(example: true)
    }

    func testFileEditorIngressLifecycle() async throws {
        guard ProcessInfo.processInfo.environment["MACHA_FILE_EDITOR_VM_TEST"] == "1" else {
            throw XCTSkip("Set MACHA_FILE_EDITOR_VM_TEST=1 to test File Editor.")
        }
        try await Self.runDisposableSupervisedInstance(example: false, fileEditor: true)
    }

    private static func runDisposableSupervisedInstance(example: Bool, fileEditor: Bool = false) async throws {
        guard let parent = ProcessInfo.processInfo.environment["MACHA_APP_VM_TEST_DIR"],
              let assets = ProcessInfo.processInfo.environment["MACHA_SUPERVISED_ASSETS_DIR"] else {
            throw XCTSkip("Set MACHA_APP_VM_TEST_DIR and MACHA_SUPERVISED_ASSETS_DIR to run this test.")
        }
        let directory = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent(fileEditor ? "file-editor-validation" :
                                    (example ? "example-app-validation" : "core-mapping-validation"), isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var safeToRemove = true
        defer { if safeToRemove { try? FileManager.default.removeItem(at: directory) } }
        try Self.copyDisposableAssets(from: URL(fileURLWithPath: assets, isDirectory: true), to: directory)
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

        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = (example || fileEditor) ? try MachaPreferences(defaults: defaults) : nil
        let runtime = try MachaRuntime(directory: directory, supervisedActivation: true, hostPortOverride: 18123,
                                       preferences: preferences,
                                       repositoryPreferences: (example || fileEditor) ? .suite(suite) : nil)
        safeToRemove = false
        do {
            _ = try await runtime.start(report: { _ in })
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("config/configuration.yaml").path))
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("config/.macha-ssl").path))
            if example || fileEditor {
                try await Self.verifyApp(directory: directory, runtime: runtime, fileEditor: fileEditor)
                XCTAssertEqual(defaults.stringArray(forKey: "AppRepositories"), [])
                try await Self.stopWhenAvailable(runtime)
                safeToRemove = true
                return
            }
            try await Self.verifyCoreRole(runtime: runtime)
            if ProcessInfo.processInfo.environment["MACHA_GIT_PULL_VM_TEST"] == "1" {
                try await Self.verifyGitPull(runtime: runtime, directory: directory)
            }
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

    private static func copyDisposableAssets(from assetDirectory: URL, to directory: URL) throws {
        for name in ["images", "snapshots", "vminit-0.60.1.ext4", "vmlinux-6.18.56-208-debug",
                     "installed-image.plist"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/cp")
            process.arguments = ["-cR", assetDirectory.appendingPathComponent(name).path,
                                 directory.appendingPathComponent(name).path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RuntimeError.startup("Unable to copy test VM artifacts") }
        }
    }

    private static func verifyApp(directory: URL, runtime: MachaRuntime, fileEditor: Bool) async throws {
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:18123/"))
        var ready = false
        for _ in 0..<90 {
            do {
                let (_, response) = try await URLSession.shared.data(from: base.appendingPathComponent("api/onboarding"))
                if (response as? HTTPURLResponse)?.statusCode == 200 {
                    ready = true
                    break
                }
            } catch {
                // Core's HTTP server may not be listening yet.
            }
            try await Task.sleep(for: .seconds(1))
        }
        guard ready else { throw RuntimeError.startup("Disposable Core did not become ready") }
        func post(_ path: String, data: Data, contentType: String) async throws -> [String: Any] {
            var request = URLRequest(url: base.appendingPathComponent(path))
            request.httpMethod = "POST"
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = data
            let (body, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let result = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                throw RuntimeError.startup("Disposable Core authentication failed")
            }
            return result
        }
        let user = try await post("api/onboarding/users", data: JSONSerialization.data(withJSONObject: [
            "name": "Example test", "username": "example-test", "password": UUID().uuidString,
            "client_id": base.absoluteString, "language": "en"
        ]), contentType: "application/json")
        let authCode = try XCTUnwrap(user["auth_code"] as? String)
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "grant_type", value: "authorization_code"),
                           URLQueryItem(name: "code", value: authCode),
                           URLQueryItem(name: "client_id", value: base.absoluteString)]
        let token = try await post("auth/token", data: Data(try XCTUnwrap(form.percentEncodedQuery).utf8),
                                   contentType: "application/x-www-form-urlencoded")
        let accessToken = try XCTUnwrap(token["access_token"] as? String)
        let socket = URLSession.shared.webSocketTask(with: try XCTUnwrap(URL(string: "ws://127.0.0.1:18123/api/websocket")))
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        func receive() async throws -> [String: Any] {
            let message = try await socket.receive()
            let data: Data
            switch message {
            case .string(let value): data = Data(value.utf8)
            case .data(let value): data = value
            @unknown default: throw RuntimeError.startup("Unexpected Core websocket response")
            }
            guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw RuntimeError.startup("Invalid Core websocket response")
            }
            return value
        }
        func send(_ object: [String: Any]) async throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
        }
        guard try await receive()["type"] as? String == "auth_required" else {
            throw RuntimeError.startup("Core websocket did not request authentication")
        }
        try await send(["type": "auth", "access_token": accessToken])
        guard try await receive()["type"] as? String == "auth_ok" else {
            throw RuntimeError.startup("Core websocket authentication failed")
        }
        var id = 0
        func request(_ path: String, method: String = "get", body: [String: Any] = [:]) async throws -> [String: Any] {
            id += 1
            try await send(["id": id, "type": "supervisor/api", "endpoint": path,
                            "method": method, "data": body, "timeout": NSNull()])
            let response = try await receive()
            guard response["id"] as? Int == id, response["success"] as? Bool == true,
                  let result = response["result"] as? [String: Any] else {
                throw RuntimeError.startup("Home Assistant rejected example app request \(path)")
            }
            return result
        }
        if fileEditor {
            let slug = "core_configurator"
            _ = try await request("/store/addons/\(slug)/install", method: "post")
            _ = try await request("/addons/\(slug)/start", method: "post")
            id += 1
            try await send(["id": id, "type": "supervisor/ingress/info", "slug": slug])
            let info = try await receive()
            let result = try XCTUnwrap(info["result"] as? [String: Any])
            let ingressURL = try XCTUnwrap(result["ingress_url"] as? String)
            id += 1
            try await send(["id": id, "type": "supervisor/ingress/session", "slug": slug])
            let sessionResult = try await receive()
            let session = try XCTUnwrap((sessionResult["result"] as? [String: Any])?["session"] as? String)
            let endpoint = try XCTUnwrap(URL(string: ingressURL, relativeTo: base)?.absoluteURL)
            let (_, denied) = try await URLSession.shared.data(from: endpoint)
            XCTAssertEqual((denied as? HTTPURLResponse)?.statusCode, 401)
            _ = try await request("/addons/\(slug)/options", method: "post", body: ["ingress_panel": true])
            id += 1
            try await send(["id": id, "type": "get_panels"])
            let enabled = try await receive()
            let enabledPanels = try XCTUnwrap(enabled["result"] as? [String: [String: Any]])
            let editorPanel = try XCTUnwrap(enabledPanels[slug])
            XCTAssertEqual(editorPanel["title"] as? String, "File editor")
            XCTAssertEqual(editorPanel["icon"] as? String, "mdi:wrench")
            XCTAssertEqual(editorPanel["require_admin"] as? Bool, true)
            _ = try await request("/addons/\(slug)/options", method: "post", body: ["ingress_panel": false])
            id += 1
            try await send(["id": id, "type": "get_panels"])
            let disabled = try await receive()
            let disabledPanels = try XCTUnwrap(disabled["result"] as? [String: [String: Any]])
            XCTAssertNil(disabledPanels[slug])
            var homepage = URLRequest(url: endpoint)
            homepage.setValue("ingress_session=\(session)", forHTTPHeaderField: "Cookie")
            var homepageData = Data()
            var status = 0
            for _ in 0..<90 {
                let (data, response) = try await URLSession.shared.data(for: homepage)
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { homepageData = data; break }
                try await Task.sleep(for: .seconds(1))
            }
            XCTAssertEqual(status, 200)
            XCTAssertTrue(String(decoding: homepageData, as: UTF8.self).contains("configurator"))
            var save = URLRequest(url: endpoint.appendingPathComponent("api/save"))
            save.httpMethod = "POST"
            save.setValue("ingress_session=\(session)", forHTTPHeaderField: "Cookie")
            save.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var form = URLComponents()
            form.queryItems = [URLQueryItem(name: "filename", value: "/homeassistant/ingress-test.txt"),
                               URLQueryItem(name: "text", value: "File Editor ingress test")]
            save.httpBody = Data(try XCTUnwrap(form.percentEncodedQuery).utf8)
            let (saveData, saveResponse) = try await URLSession.shared.data(for: save)
            XCTAssertEqual((saveResponse as? HTTPURLResponse)?.statusCode, 200)
            let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: saveData) as? [String: Any])
            XCTAssertEqual(saved["error"] as? Bool, false)
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("config/ingress-test.txt"),
                                      encoding: .utf8), "File Editor ingress test")
            var file = URLComponents(url: endpoint.appendingPathComponent("api/file"), resolvingAgainstBaseURL: true)
            file?.queryItems = [URLQueryItem(name: "filename", value: "/homeassistant/ingress-test.txt")]
            var read = URLRequest(url: try XCTUnwrap(file?.url))
            read.setValue("ingress_session=\(session)", forHTTPHeaderField: "Cookie")
            let (readData, readResponse) = try await URLSession.shared.data(for: read)
            XCTAssertEqual((readResponse as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(String(decoding: readData, as: UTF8.self), "File Editor ingress test")
            var upload = URLRequest(url: endpoint.appendingPathComponent("api/upload"))
            upload.httpMethod = "POST"
            upload.setValue("ingress_session=\(session)", forHTTPHeaderField: "Cookie")
            upload.setValue("multipart/form-data; boundary=macha-test", forHTTPHeaderField: "Content-Type")
            upload.httpBody = Data((
                "--macha-test\r\nContent-Disposition: form-data; name=\"path\"\r\n\r\n/homeassistant\r\n" +
                "--macha-test\r\nContent-Disposition: form-data; name=\"file\"; " +
                "filename=\"ingress-upload.txt\"\r\nContent-Type: text/plain\r\n\r\n" +
                "Uploaded through ingress\r\n--macha-test--\r\n"
            ).utf8)
            let (uploadData, uploadResponse) = try await URLSession.shared.data(for: upload)
            XCTAssertEqual((uploadResponse as? HTTPURLResponse)?.statusCode, 200)
            let uploaded = try XCTUnwrap(JSONSerialization.jsonObject(with: uploadData) as? [String: Any])
            XCTAssertEqual(uploaded["error"] as? Bool, false)
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("config/ingress-upload.txt"),
                                      encoding: .utf8), "Uploaded through ingress")
            _ = try await request("/addons/\(slug)/stop", method: "post")
            let (_, stopped) = try await URLSession.shared.data(for: homepage)
            XCTAssertEqual((stopped as? HTTPURLResponse)?.statusCode, 503)
            _ = try await request("/addons/\(slug)/start", method: "post")
            _ = try await request("/addons/\(slug)/restart", method: "post")
            var restartedStatus = 0
            for _ in 0..<90 {
                let (_, response) = try await URLSession.shared.data(for: read)
                restartedStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
                if restartedStatus == 200 { break }
                try await Task.sleep(for: .seconds(1))
            }
            XCTAssertEqual(restartedStatus, 200)
            _ = try await request("/addons/\(slug)/stop", method: "post")
            _ = try await request("/addons/\(slug)/uninstall", method: "post")
            let (_, removed) = try await URLSession.shared.data(for: homepage)
            XCTAssertEqual((removed as? HTTPURLResponse)?.statusCode, 404)
            try await verifyIngressWebSocket(directory: directory, runtime: runtime, session: session, base: base)
            try await verifyIngressUpload(directory: directory, runtime: runtime, session: session, base: base)
            return
        }
        let repository = try await request("/store/repositories", method: "post", body: [
            "repository": "https://github.com/home-assistant/apps-example"
        ])
        let repositorySlug = try XCTUnwrap(repository["slug"] as? String)
        let slug = "\(repositorySlug)_example"
        let catalog = try await request("/store/addons")
        let listed = try XCTUnwrap(catalog["addons"] as? [[String: Any]])
        XCTAssertTrue(listed.contains { $0["slug"] as? String == slug })
        _ = try await request("/store/addons/\(slug)/install", method: "post")
        id += 1
        try await send(["id": id, "type": "supervisor/ingress/info", "slug": slug])
        let typedInfo = try await receive()
        guard typedInfo["id"] as? Int == id, typedInfo["success"] as? Bool == true else {
            throw RuntimeError.startup("Home Assistant could not decode example app details")
        }
        let validation = try await request("/addons/\(slug)/options/validate", method: "post",
                                           body: ["message": "Example integration test"])
        XCTAssertEqual(validation["valid"] as? Bool, true)
        _ = try await request("/addons/\(slug)/options", method: "post",
                              body: ["options": ["message": "Example integration test"]])
        _ = try await request("/addons/\(slug)/start", method: "post")
        let started = try await request("/addons/\(slug)/info")
        XCTAssertEqual(started["state"] as? String, "started")
        let output = directory.appendingPathComponent("share/example_app_output.txt")
        for _ in 0..<90 {
            if FileManager.default.fileExists(atPath: output.path) { break }
            try await Task.sleep(for: .seconds(1))
        }
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "All done!\n")
        var logRequest = URLRequest(url: base.appendingPathComponent("api/hassio/addons/\(slug)/logs"))
        logRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (logData, logResponse) = try await URLSession.shared.data(for: logRequest)
        XCTAssertEqual((logResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: logData, as: UTF8.self).contains("Example integration test"))
        _ = try await request("/addons/\(slug)/restart", method: "post")
        _ = try await request("/addons/\(slug)/stop", method: "post")
        let stopped = try await request("/addons/\(slug)/info")
        XCTAssertEqual(stopped["state"] as? String, "stopped")
        _ = try await request("/addons/\(slug)/start", method: "post")
        _ = try await request("/addons/\(slug)/uninstall", method: "post")
        let installed = try await request("/addons")
        XCTAssertFalse((try XCTUnwrap(installed["addons"] as? [[String: Any]])).contains {
            $0["slug"] as? String == slug
        })
        _ = try await request("/store/repositories/\(repositorySlug)", method: "delete")
        let repositories = try await request("/store")
        XCTAssertFalse((try XCTUnwrap(repositories["repositories"] as? [[String: Any]])).contains {
            $0["slug"] as? String == repositorySlug
        })
        let supervisorLog = try String(contentsOf: directory.appendingPathComponent("logs/supervisor.log"),
                                       encoding: .utf8)
        for operation in ["install", "configuration", "start", "restart", "stop", "removal"] {
            XCTAssertTrue(supervisorLog.contains("App \(slug) \(operation) completed."), operation)
        }
    }

    private static func verifyIngressUpload(directory: URL, runtime: MachaRuntime,
                                            session: String, base: URL) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let capture = UploadCapture(loop: group.next())
        let app = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.pipeline.configureHTTPServerPipeline().flatMap {
                channel.pipeline.addHandler(UploadApp(capture: capture))
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(app.localAddress?.port)
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("upload-registry"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("upload-data"))
        let guest = IngressSocketGuest()
        let fakeRuntime = SupervisorAppRuntime(registry: registry, data: data, launch: { _, _ in guest },
                                               report: { _ in })
        let definition = try SupervisorAppDefinition(slug: "test_upload", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
            "ingress": true, "ingress_stream": true, "ingress_port": port
        ])
        try await registry.register(definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64)))
        try await fakeRuntime.activate()
        try await fakeRuntime.start("test_upload")
        let router = try await runtime.supervisorRouterForTesting()
        let ingress = try XCTUnwrap(router.ingress)
        let (originalRuntime, _) = try await runtime.appRuntimeForTesting()
        await ingress.attach(fakeRuntime)
        do {
            let current = try await registry.get("test_upload")
            let path = try await ingress.url(for: XCTUnwrap(current))
            let endpoint = try XCTUnwrap(URL(string: XCTUnwrap(path) + "upload",
                                            relativeTo: base)?.absoluteURL)
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("ingress_session=\(session)", forHTTPHeaderField: "Cookie")
            let count = 17 * 1024 * 1024 + 19
            request.httpBody = Data(repeating: 65, count: count)
            let (body, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(String(decoding: body, as: UTF8.self), "\(count):\(count * 65)")
            await ingress.attach(originalRuntime)
            try await fakeRuntime.suspend()
            try await app.close().get()
            try await group.shutdownGracefully()
        } catch {
            await ingress.attach(originalRuntime)
            try? await fakeRuntime.suspend()
            try? await app.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    private static func verifyIngressWebSocket(directory: URL, runtime: MachaRuntime,
                                               session: String, base: URL) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let app = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            let upgrader = NIOWebSocketServerUpgrader(shouldUpgrade: { channel, _ in
                channel.eventLoop.makeSucceededFuture(HTTPHeaders())
            }, upgradePipelineHandler: { channel, _ in
                channel.pipeline.addHandler(IngressSocketEcho())
            })
            return channel.pipeline.configureHTTPServerPipeline(
                withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
            )
        }.bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(app.localAddress?.port)
        let registry = try SupervisorAppRegistry(directory: directory.appendingPathComponent("ws-registry"))
        let data = try SupervisorAppData(directory: directory.appendingPathComponent("ws-data"))
        let guest = IngressSocketGuest()
        let fakeRuntime = SupervisorAppRuntime(registry: registry, data: data, launch: { _, _ in guest },
                                               report: { _ in })
        let definition = try SupervisorAppDefinition(slug: "test_websocket", configuration: [
            "version": "1", "arch": ["aarch64"], "image": "ghcr.io/example/app",
            "ingress": true, "ingress_port": port
        ])
        let record = definition.record(imageDigest: "sha256:" + String(repeating: "a", count: 64))
        try await registry.register(record)
        try await fakeRuntime.activate()
        try await fakeRuntime.start(record.slug)
        let router = try await runtime.supervisorRouterForTesting()
        let ingress = try XCTUnwrap(router.ingress)
        let (originalRuntime, _) = try await runtime.appRuntimeForTesting()
        await ingress.attach(fakeRuntime)
        do {
            let current = try await registry.get(record.slug)
            let path = try await ingress.url(for: XCTUnwrap(current))
            let endpoint = try XCTUnwrap(URL(string: XCTUnwrap(path) + "socket?key=value",
                                            relativeTo: base)?.absoluteURL)
            var components = try XCTUnwrap(URLComponents(url: endpoint, resolvingAgainstBaseURL: true))
            components.scheme = "ws"
            var request = URLRequest(url: try XCTUnwrap(components.url))
            request.setValue("ingress_session=\(session)", forHTTPHeaderField: "Cookie")
            let socket = URLSession.shared.webSocketTask(with: request)
            socket.resume()
            let timeout = Task {
                try await Task.sleep(for: .seconds(10))
                socket.cancel(with: .goingAway, reason: nil)
            }
            defer { timeout.cancel(); socket.cancel(with: .goingAway, reason: nil) }
            let greeting = try await socket.receive()
            guard case .string("ready") = greeting else { throw RuntimeError.startup("Missing ingress greeting") }
            try await socket.send(.string("home-assistant ingress"))
            let echo = try await socket.receive()
            guard case .string("home-assistant ingress") = echo else {
                throw RuntimeError.startup("Ingress WebSocket echo failed")
            }
            await ingress.attach(originalRuntime)
            try await fakeRuntime.suspend()
            try await app.close().get()
            try await group.shutdownGracefully()
        } catch {
            await ingress.attach(originalRuntime)
            try? await fakeRuntime.suspend()
            try? await app.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    private static func verifyGitPull(runtime: MachaRuntime, directory: URL) async throws {
        let (apps, _) = try await runtime.appRuntimeForTesting()
        let repository = directory.appendingPathComponent("share/repository", isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        func git(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", repository.path] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RuntimeError.startup("Git fixture setup failed") }
        }
        try git(["init", "--initial-branch=main"])
        try git(["config", "user.name", "VM test"])
        try git(["config", "user.email", "vm-test@example.invalid"])
        let configuration = repository.appendingPathComponent("configuration.yaml")
        try Data("default_config:\n".utf8).write(to: configuration)
        try git(["add", "configuration.yaml"])
        try git(["commit", "-m", "Initial fixture", "-m",
                 "Co-authored-by: Copilot App <223556219+Copilot@users.noreply.github.com>"])

        let clone = directory.appendingPathComponent("git-clone", isDirectory: true)
        let cloneProcess = Process()
        cloneProcess.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        cloneProcess.arguments = ["clone", "--quiet", "--no-hardlinks", repository.path, clone.path]
        cloneProcess.standardOutput = FileHandle.nullDevice
        cloneProcess.standardError = FileHandle.nullDevice
        try cloneProcess.run()
        cloneProcess.waitUntilExit()
        guard cloneProcess.terminationStatus == 0 else { throw RuntimeError.startup("Git fixture clone failed") }
        let setRemote = Process()
        setRemote.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        setRemote.arguments = ["-C", clone.path, "remote", "set-url", "origin", "/share/repository"]
        setRemote.standardOutput = FileHandle.nullDevice
        setRemote.standardError = FileHandle.nullDevice
        try setRemote.run()
        setRemote.waitUntilExit()
        guard setRemote.terminationStatus == 0 else { throw RuntimeError.startup("Git fixture remote failed") }
        try Data("default_config:\n".utf8).write(
            to: directory.appendingPathComponent("config/configuration.yaml"))
        try FileManager.default.moveItem(at: clone.appendingPathComponent(".git"),
                                         to: directory.appendingPathComponent("config/.git"))

        let options: [String: Any] = [
            "repository": "/share/repository", "git_branch": "main", "git_remote": "origin",
            "auto_restart": true, "restart_ignore": [] as [String], "git_command": "pull", "git_prune": false,
            "deployment_key": [] as [String], "deployment_user": "", "deployment_password": "",
            "deployment_key_protocol": "rsa", "repeat": ["active": false, "interval": 300]
        ]
        var defaults = options
        defaults["repository"] = NSNull()
        let config: [String: Any] = [
            "name": "Git Pull", "slug": "git_pull", "description": "Disposable test fixture",
            "version": "9.1.1", "arch": ["aarch64"], "image": "ghcr.io/home-assistant/app-git-pull",
            "hassio_api": true, "hassio_role": "homeassistant", "init": false, "map": ["config:rw", "share:ro"],
            "options": defaults,
            "schema": [
                "repository": "str", "git_branch": "str", "git_remote": "str", "auto_restart": "bool",
                "restart_ignore": ["str"], "git_command": "list(pull|reset)", "git_prune": "bool",
                "deployment_key": ["password"], "deployment_user": "str", "deployment_password": "password",
                "deployment_key_protocol": "match(rsa|ecdsa|ed25519)", "repeat": ["active": "bool", "interval": "int"]
            ] as [String: Any]
        ]
        let catalog = directory.appendingPathComponent("apps/repositories/core")
        try FileManager.default.createDirectory(at: catalog.appendingPathComponent(".git"),
                                                withIntermediateDirectories: true)
        let catalogApp = catalog.appendingPathComponent("git_pull")
        try FileManager.default.createDirectory(at: catalogApp, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: config).write(to: catalogApp.appendingPathComponent("config.json"))
        let definition = try SupervisorAppDefinition(slug: "core_git_pull", configuration: config)
        try await apps.prepare(definition)
        let router = try await runtime.supervisorRouterForTesting()
        let validation = await router.response(to: SupervisorHTTPRequest(
            method: "POST", target: "/addons/core_git_pull/options/validate",
            range: nil, body: Data("{}".utf8)
        ))
        XCTAssertEqual(validation.status, 200)
        guard case .data(let validationBody) = validation.body,
              let envelope = try JSONSerialization.jsonObject(with: validationBody) as? [String: Any],
              let result = envelope["data"] as? [String: Any] else {
            throw RuntimeError.startup("Git Pull options validation returned an invalid response")
        }
        XCTAssertEqual(result["valid"] as? Bool, false)
        XCTAssertEqual(result["message"] as? String, "Invalid app option: repository.")
        XCTAssertTrue(result["pwned"] is NSNull)
        let configured = await router.response(to: SupervisorHTTPRequest(
            method: "POST", target: "/addons/core_git_pull/options", range: nil,
            body: try JSONSerialization.data(withJSONObject: ["options": options])
        ))
        XCTAssertEqual(configured.status, 200)
        let valid = await router.response(to: SupervisorHTTPRequest(
            method: "POST", target: "/addons/core_git_pull/options/validate",
            range: nil, body: Data("{}".utf8)
        ))
        guard case .data(let validBody) = valid.body,
              let validEnvelope = try JSONSerialization.jsonObject(with: validBody) as? [String: Any],
              let validResult = validEnvelope["data"] as? [String: Any] else {
            throw RuntimeError.startup("Git Pull options validation returned an invalid response")
        }
        XCTAssertEqual(validResult["valid"] as? Bool, true)
        let log = directory.appendingPathComponent("logs/core_git_pull.log")
        func failure(_ text: String) -> RuntimeError {
            let errors = text.split(separator: "\n").suffix(80).joined(separator: "; ")
                .replacingOccurrences(of: #"[0-9a-f]{64}"#, with: "<redacted>",
                                      options: .regularExpression)
            return .startup("Git Pull did not complete the expected operation: \(errors)")
        }
        func runAndWait(for expected: String) async throws {
            let response = await router.response(to: SupervisorHTTPRequest(
                method: "POST", target: "/addons/core_git_pull/start", range: nil, body: Data()
            ))
            guard response.status == 200 else {
                throw RuntimeError.startup("Git Pull start request failed: \(response.status)")
            }
            for _ in 0..<180 {
                let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                let state = try await apps.registry.get("core_git_pull")?.state
                if state == .interrupted {
                    guard text.contains(expected) else {
                        throw failure(text)
                    }
                    return
                }
                try await Task.sleep(for: .seconds(1))
            }
            throw failure((try? String(contentsOf: log, encoding: .utf8)) ?? "")
        }
        try await runAndWait(for: "Nothing has changed.")
        let follow = await router.response(to: SupervisorHTTPRequest(
            method: "GET", target: "/addons/core_git_pull/logs/follow?lines=100", range: nil, body: Data()
        ))
        XCTAssertEqual(follow.status, 200)
        guard case .stream(let stream) = follow.body else { throw RuntimeError.startup("App log stream unavailable") }
        var iterator = stream.makeAsyncIterator()
        let snapshot = try await iterator.next()
        XCTAssertTrue(String(decoding: try XCTUnwrap(snapshot), as: UTF8.self).contains("Nothing has changed."))
        let supervisorLogURL = directory.appendingPathComponent("logs/supervisor.log")
        let previousLog = try String(contentsOf: supervisorLogURL, encoding: .utf8)
        try Data("default_config:\n# changed\n".utf8).write(to: configuration)
        try git(["add", "configuration.yaml"])
        try git(["commit", "-m", "Update fixture", "-m",
                 "Co-authored-by: Copilot App <223556219+Copilot@users.noreply.github.com>"])
        try await runAndWait(for: "Restart Home-Assistant")
        let streamed = try await iterator.next()
        XCTAssertFalse(try XCTUnwrap(streamed).isEmpty)
        let supervisorLog = try String(contentsOf: supervisorLogURL, encoding: .utf8)
        for event in ["Core configuration check completed.", "Core restart completed."] {
            guard supervisorLog.components(separatedBy: event).count > previousLog.components(separatedBy: event).count else {
                throw RuntimeError.startup("Git Pull did not complete \(event)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("config/configuration.yaml")),
                       Data("default_config:\n# changed\n".utf8))
    }

    private static func verifyCoreRole(runtime: MachaRuntime) async throws {
        let router = try await runtime.supervisorRouterForTesting()
        let token = try SupervisorAppGateway.makeToken()
        let gateway = try await SupervisorAppGateway.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            slug: "core_git_pull", supervisorAPI: true, supervisorRole: .homeassistant,
            handler: { await router.response(to: $0) }
        )
        do {
            let selectedPort = await gateway.port
            let port = try XCTUnwrap(selectedPort)
            for path in ["/core/check", "/core/restart"] {
                var response: HTTPURLResponse?
                for attempt in 0..<40 {
                    var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
                    request.httpMethod = "POST"
                    request.timeoutInterval = 240
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    let (_, result) = try await URLSession.shared.data(for: request)
                    response = result as? HTTPURLResponse
                    if response?.statusCode != 409 { break }
                    if attempt == 39 { break }
                    try await Task.sleep(for: .milliseconds(250))
                }
                XCTAssertEqual(response?.statusCode, 200, path)
            }
            try await gateway.stop()
        } catch {
            try await gateway.stop()
            throw error
        }
    }

    private static func verifySeparatedBackupAndRestore(directory: URL) async throws {
        let config = directory.appendingPathComponent("helper-config")
        let ssl = directory.appendingPathComponent("helper-ssl")
        for path in [config, ssl] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try Data("default_config:\n".utf8).write(to: config.appendingPathComponent("configuration.yaml"))
        var state: UInt32 = 0x12345678
        let large = Data((0..<1_100_000).map { _ in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(truncatingIfNeeded: state)
        })
        try large.write(to: config.appendingPathComponent("fixture-密碼.bin"))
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
            for (name, password) in [("plain", nil), ("encrypted", "test-密碼")] as [(String, String?)] {
                let work = directory.appendingPathComponent("helper-backup-\(name)/job/output")
                let candidate = directory.appendingPathComponent("helper-restore-\(name)/candidate")
                for path in [work, candidate.appendingPathComponent("homeassistant"),
                             candidate.appendingPathComponent(".macha-ssl")] {
                    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                }
                let request = try JSONSerialization.data(withJSONObject: [
                    "name": "Mapping fixture", "slug": "12345678", "date": "2026-01-01T00:00:00+00:00",
                    "extra": [:] as [String: String], "password": password as Any? ?? NSNull(),
                    "include_database": false, "include_ssl": true
                ])
                try await BackupArchiveCreator.createWithTimeout(
                    workspace: work, source: config, ssl: ssl, request: request,
                    maximumBytes: 32 * 1024 * 1024)
                let inspection = try SupervisorBackupMetadataInspector.inspect(
                    workspace: work, maxArchiveBytes: 32 * 1024 * 1024)
                XCTAssertEqual(inspection.metadata.slug, "12345678")
                XCTAssertEqual(inspection.metadata.folders, ["ssl"])
                let validated = try BackupArchiveValidator.validate(
                    workspace: work, seal: inspection.seal, password: password, maxEntries: 1000, maxBytes: 4_000_000)
                XCTAssertEqual(validated.slug, "12345678")
                XCTAssertTrue(validated.sslPresent)
                let job = SupervisorJob(id: UUID(), kind: .restore, created: Date(), version: 1,
                                        state: .running, reference: nil, error: nil)
                _ = try await SupervisorRestorePipeline.validate(
                    job: job, slug: "12345678", image: image, archive: work, password: password,
                    maxEntries: 1000, maxBytes: 4_000_000, maxArchiveBytes: 32 * 1024 * 1024)
                let restore = try JSONSerialization.data(withJSONObject: [
                    "password": password as Any? ?? NSNull(), "restore_database": false,
                    "restore_ssl": true, "separate_ssl": true
                ])
                try await IsolatedBackupHelper.run(
                    image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
                    runs: runs, workspace: candidate, source: work, sslSource: ssl,
                    separateConfiguration: true, request: restore, output: Console(), errors: Console()
                )
                XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("homeassistant/configuration.yaml")),
                               Data("default_config:\n".utf8))
                XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("homeassistant/fixture-密碼.bin")),
                               large)
                XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent(".macha-ssl/cert.pem")),
                               Data("fixture certificate".utf8))
                XCTAssertFalse(FileManager.default.fileExists(
                    atPath: candidate.appendingPathComponent("homeassistant/.macha-ssl").path))
            }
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
                selfInfo: { record in await apps.selfInfo(for: record) },
                selfOptions: { record in await apps.selfOptions(for: record) }, report: { NSLog("%@", $0) }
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
        let ssl = directory.appendingPathComponent("ssl")
        try FileManager.default.createDirectory(at: ssl, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("config"),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data("configuration".utf8).write(to: directory.appendingPathComponent("config/configuration.yaml"))
        try Data("private".utf8).write(to: ssl.appendingPathComponent("certificate.pem"))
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
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("config/result"),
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
