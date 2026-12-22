import Darwin
import Foundation

public enum SupervisorCLISocketError: Error, LocalizedError, Equatable, Sendable {
    case notRunning
    case invalidDirectory
    case invalidPointer

    public var errorDescription: String? {
        switch self {
        case .notRunning:
            "macHA is not running. Start macHA.app and try again."
        case .invalidDirectory:
            "macHA data or socket directory has unsafe permissions."
        case .invalidPointer:
            "macHA CLI socket pointer is invalid."
        }
    }
}

public enum SupervisorCLISocket {
    public static let bundledVersion = "6.2.0"
    public static let pointerFileName = "cli-socket"

    public static func defaultDataDirectory() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false)
        return support.appendingPathComponent("macha", isDirectory: true)
    }

    public static func publish(socket: URL, in directory: URL) throws {
        guard socket.isFileURL, socket.path.hasPrefix("/") else {
            throw SupervisorCLISocketError.invalidPointer
        }
        let dirFD = try openPrivateDirectory(directory)
        defer { close(dirFD) }

        let tempName = ".\(pointerFileName).\(UUID().uuidString)"
        let fd = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let payload = Array((socket.path + "\n").utf8)
        var written = 0
        while written < payload.count {
            let count = payload.withUnsafeBytes { buffer in
                write(fd, buffer.baseAddress!.advanced(by: written), payload.count - written)
            }
            if count < 0 {
                let code = errno
                close(fd)
                _ = unlinkat(dirFD, tempName, 0)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            written += count
        }
        guard close(fd) == 0 else {
            let code = errno
            _ = unlinkat(dirFD, tempName, 0)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard renameat(dirFD, tempName, dirFD, pointerFileName) == 0 else {
            let code = errno
            _ = unlinkat(dirFD, tempName, 0)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    public static func clear(in directory: URL) {
        guard let dirFD = try? openPrivateDirectory(directory) else { return }
        defer { close(dirFD) }
        _ = unlinkat(dirFD, pointerFileName, 0)
    }

    public static func resolve(in directory: URL, verifyReachable: Bool = true) throws -> URL {
        let dirFD: Int32
        do {
            dirFD = try openPrivateDirectory(directory)
        } catch let error as POSIXError where error.code == .ENOENT {
            throw SupervisorCLISocketError.notRunning
        }
        defer { close(dirFD) }

        let fd = openat(dirFD, pointerFileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT {
                throw SupervisorCLISocketError.notRunning
            }
            throw SupervisorCLISocketError.invalidPointer
        }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(),
            info.st_size > 0, info.st_size <= 1024
        else {
            throw SupervisorCLISocketError.invalidPointer
        }

        var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
        let totalBytes = buffer.count
        var offset = 0
        while offset < totalBytes {
            let remaining = totalBytes - offset
            let count = buffer.withUnsafeMutableBytes { ptr in
                read(fd, ptr.baseAddress!.advanced(by: offset), remaining)
            }
            if count <= 0 { break }
            offset += count
        }
        let rawPath = String(decoding: buffer.prefix(offset), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard rawPath.hasPrefix("/"), !rawPath.contains("\0"),
            rawPath.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        else {
            throw SupervisorCLISocketError.invalidPointer
        }

        let socketURL = URL(fileURLWithPath: rawPath)
        let socketParent = socketURL.deletingLastPathComponent()
        let parentFD: Int32
        do {
            parentFD = try openPrivateDirectory(socketParent)
        } catch let error as POSIXError where error.code == .ENOENT {
            throw SupervisorCLISocketError.notRunning
        }
        defer { close(parentFD) }

        var socketInfo = stat()
        guard fstatat(parentFD, socketURL.lastPathComponent, &socketInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT {
                throw SupervisorCLISocketError.notRunning
            }
            throw SupervisorCLISocketError.invalidPointer
        }
        guard socketInfo.st_mode & S_IFMT == S_IFSOCK, socketInfo.st_uid == getuid() else {
            throw SupervisorCLISocketError.invalidPointer
        }

        if verifyReachable && !isUnixSocketListening(path: rawPath) {
            throw SupervisorCLISocketError.notRunning
        }
        return socketURL
    }

    private static func openPrivateDirectory(_ directory: URL) throws -> Int32 {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw SupervisorCLISocketError.invalidDirectory
        }
        return fd
    }

    private static func isUnixSocketListening(path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { rawBuffer in
            rawBuffer.copyBytes(from: bytes)
            rawBuffer[bytes.count] = 0
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, length)
            }
        }
        return result == 0
    }
}

public enum SupervisorCLILauncher {
    public enum Resolution: Equatable, Sendable {
        case exec(executable: URL, environment: [String: String])
        case failure(message: String)
    }

    public static func bundledBinaryURL(launcherExecutable: URL) -> URL {
        launcherExecutable
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent("ha-cli")
    }

    public static func resolve(
        arguments: [String],
        environment: [String: String],
        launcherExecutable: URL,
        resolveSocket: () throws -> URL,
        isExecutable: (URL) -> Bool = { FileManager.default.isExecutableFile(atPath: $0.path) }
    ) -> Resolution {
        let binaryURL = bundledBinaryURL(launcherExecutable: launcherExecutable)
        guard isExecutable(binaryURL) else {
            return .failure(message: "Bundled Home Assistant CLI binary not found at \(binaryURL.path).")
        }

        if hasExplicitEndpointOverride(arguments: arguments, environment: environment) {
            return .exec(executable: binaryURL, environment: environment)
        }

        do {
            let socketURL = try resolveSocket()
            var updatedEnv = environment
            updatedEnv["SUPERVISOR_SOCKET"] = socketURL.path
            return .exec(executable: binaryURL, environment: updatedEnv)
        } catch {
            if isOfflineCommand(arguments: arguments) {
                return .exec(executable: binaryURL, environment: environment)
            }
            return .failure(message: error.localizedDescription)
        }
    }

    static func hasExplicitEndpointOverride(arguments: [String], environment: [String: String]) -> Bool {
        if let socket = environment["SUPERVISOR_SOCKET"], !socket.isEmpty {
            return true
        }
        if let endpoint = environment["SUPERVISOR_ENDPOINT"], !endpoint.isEmpty {
            return true
        }
        for arg in arguments.dropFirst() {
            if arg == "--" { break }
            if arg == "--endpoint" || arg.hasPrefix("--endpoint=") {
                return true
            }
        }
        return false
    }

    static func isOfflineCommand(arguments: [String]) -> Bool {
        let args = Array(arguments.dropFirst())
        if args.isEmpty { return true }
        var firstPositional: String?
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" { break }
            if arg == "-h" || arg == "--help" {
                return true
            }
            if arg.hasPrefix("-") {
                if !arg.contains("="),
                    ["--api-token", "--config", "--endpoint", "--hass-source", "--log-level"].contains(arg)
                {
                    index += 2
                    continue
                }
                index += 1
                continue
            }
            firstPositional = arg
            break
        }
        guard let command = firstPositional else { return true }
        return ["help", "completion", "__complete", "__completeNoDesc", "version"].contains(command)
    }
}
