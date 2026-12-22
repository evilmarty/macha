import Darwin
import Foundation
import XCTest

@testable import MachaCore

final class SupervisorCLISocketTests: XCTestCase {
    func testPublishResolveAndClearWithListeningSocket() throws {
        let dataDir = try makePrivateTempDir(prefix: "macha-cli-data")
        let socketDir = try makePrivateTempDir(prefix: "macha-sv")
        defer {
            try? FileManager.default.removeItem(at: dataDir)
            try? FileManager.default.removeItem(at: socketDir)
        }

        let socketURL = socketDir.appendingPathComponent("supervisor.sock")
        let serverFD = try bindAndListenUnixSocket(at: socketURL.path)
        defer { close(serverFD) }

        try SupervisorCLISocket.publish(socket: socketURL, in: dataDir)
        let resolved = try SupervisorCLISocket.resolve(in: dataDir)
        XCTAssertEqual(resolved.path, socketURL.path)

        SupervisorCLISocket.clear(in: dataDir)
        XCTAssertThrowsError(try SupervisorCLISocket.resolve(in: dataDir)) { error in
            XCTAssertEqual(error as? SupervisorCLISocketError, .notRunning)
        }
    }

    func testResolveRejectsStaleSocket() throws {
        let dataDir = try makePrivateTempDir(prefix: "macha-cli-data")
        let socketDir = try makePrivateTempDir(prefix: "macha-sv")
        defer {
            try? FileManager.default.removeItem(at: dataDir)
            try? FileManager.default.removeItem(at: socketDir)
        }

        let socketURL = socketDir.appendingPathComponent("supervisor.sock")
        let serverFD = try bindAndListenUnixSocket(at: socketURL.path)
        close(serverFD)  // Socket file remains on disk, but nothing is listening.

        try SupervisorCLISocket.publish(socket: socketURL, in: dataDir)
        XCTAssertThrowsError(try SupervisorCLISocket.resolve(in: dataDir)) { error in
            XCTAssertEqual(error as? SupervisorCLISocketError, .notRunning)
        }
    }

    func testPublishAndResolveRejectUnsafeDirectoryPermissions() throws {
        let unsafeDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macha-cli-unsafe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: unsafeDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: unsafeDir) }

        let socketURL = URL(fileURLWithPath: "/tmp/macha-sv-test/supervisor.sock")
        XCTAssertThrowsError(try SupervisorCLISocket.publish(socket: socketURL, in: unsafeDir)) { error in
            XCTAssertEqual(error as? SupervisorCLISocketError, .invalidDirectory)
        }
        XCTAssertThrowsError(try SupervisorCLISocket.resolve(in: unsafeDir)) { error in
            XCTAssertEqual(error as? SupervisorCLISocketError, .invalidDirectory)
        }
    }

    func testLauncherResolution() throws {
        let fakeApp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "macHA-\(UUID().uuidString).app", isDirectory: true)
        let macOSDir = fakeApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let helpersDir = fakeApp.appendingPathComponent("Contents/Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helpersDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeApp) }

        let launcher = macOSDir.appendingPathComponent("ha")
        let haCli = helpersDir.appendingPathComponent("ha-cli")
        FileManager.default.createFile(atPath: launcher.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        FileManager.default.createFile(atPath: haCli.path, contents: Data(), attributes: [.posixPermissions: 0o755])

        // Online resolution injects SUPERVISOR_SOCKET.
        let runningSocket = URL(fileURLWithPath: "/tmp/macha-sv-12345678/supervisor.sock")
        let online = SupervisorCLILauncher.resolve(
            arguments: ["ha", "core", "info"],
            environment: ["PATH": "/usr/bin"],
            launcherExecutable: launcher,
            resolveSocket: { runningSocket }
        )
        XCTAssertEqual(
            online,
            .exec(
                executable: haCli.resolvingSymlinksInPath(),
                environment: ["PATH": "/usr/bin", "SUPERVISOR_SOCKET": runningSocket.path]
            )
        )

        // When macHA is not running, online commands fail cleanly.
        let offlineFailure = SupervisorCLILauncher.resolve(
            arguments: ["ha", "core", "info"],
            environment: [:],
            launcherExecutable: launcher,
            resolveSocket: { throw SupervisorCLISocketError.notRunning }
        )
        XCTAssertEqual(
            offlineFailure,
            .failure(message: SupervisorCLISocketError.notRunning.localizedDescription)
        )

        // Offline commands (--help, completion) still pass through when macHA is not running.
        for args in [["ha", "--help"], ["ha", "help", "core"], ["ha", "completion", "zsh"], ["ha"]] {
            let offlineAllowed = SupervisorCLILauncher.resolve(
                arguments: args,
                environment: [:],
                launcherExecutable: launcher,
                resolveSocket: { throw SupervisorCLISocketError.notRunning }
            )
            XCTAssertEqual(offlineAllowed, .exec(executable: haCli.resolvingSymlinksInPath(), environment: [:]))
        }

        // Explicit --endpoint / SUPERVISOR_ENDPOINT / SUPERVISOR_SOCKET overrides bypass socket lookup.
        let endpointFlag = SupervisorCLILauncher.resolve(
            arguments: ["ha", "--endpoint", "http://192.168.1.2", "info"],
            environment: [:],
            launcherExecutable: launcher,
            resolveSocket: { throw SupervisorCLISocketError.notRunning }
        )
        XCTAssertEqual(endpointFlag, .exec(executable: haCli.resolvingSymlinksInPath(), environment: [:]))

        let endpointEnv = SupervisorCLILauncher.resolve(
            arguments: ["ha", "info"],
            environment: ["SUPERVISOR_ENDPOINT": "http://192.168.1.2"],
            launcherExecutable: launcher,
            resolveSocket: { throw SupervisorCLISocketError.notRunning }
        )
        XCTAssertEqual(
            endpointEnv,
            .exec(
                executable: haCli.resolvingSymlinksInPath(),
                environment: ["SUPERVISOR_ENDPOINT": "http://192.168.1.2"]
            )
        )
    }

    private func makePrivateTempDir(prefix: String) throws -> URL {
        var template = Array("/tmp/\(prefix)-XXXXXXXX".utf8CString)
        guard let ptr = mkdtemp(&template) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return URL(fileURLWithPath: String(cString: ptr), isDirectory: true)
    }

    private func bindAndListenUnixSocket(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            rawBuffer.copyBytes(from: bytes)
            rawBuffer[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, len)
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }
}
