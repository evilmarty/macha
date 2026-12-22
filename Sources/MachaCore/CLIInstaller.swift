import Foundation

public enum CLIInstallStatus: Equatable, Sendable {
    case installed(linkURL: URL, targetURL: URL)
    case installedElsewhere(linkURL: URL, currentTarget: URL)
    case conflict(linkURL: URL)
    case notInstalled(linkURL: URL)
    case unavailable
}

public enum CLIInstallerError: Error, LocalizedError, Equatable, Sendable {
    case unavailable
    case conflict(URL)
    case privilegeEscalationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "The ha CLI is only available when running from macHA.app."
        case .conflict(let url):
            "\(url.path) already exists and is not managed by macHA. Remove or rename it first."
        case .privilegeEscalationFailed(let detail):
            detail.isEmpty ? "Administrator authorization was cancelled or failed." : detail
        }
    }
}

public enum CLIInstaller {
    public static let defaultLinkURL = URL(fileURLWithPath: "/usr/local/bin/ha")

    public static func bundledCLIURL(bundleURL: URL = Bundle.main.bundleURL) -> URL? {
        guard bundleURL.pathExtension == "app" else { return nil }
        let candidate =
            bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent("ha")
        guard FileManager.default.isExecutableFile(atPath: candidate.path) else { return nil }
        return candidate
    }

    public static func status(
        linkURL: URL = defaultLinkURL,
        bundledCLIURL: URL? = Self.bundledCLIURL()
    ) -> CLIInstallStatus {
        guard let bundledCLIURL else { return .unavailable }
        let fileManager = FileManager.default
        guard let attributes = try? fileManager.attributesOfItem(atPath: linkURL.path) else {
            return .notInstalled(linkURL: linkURL)
        }
        guard (attributes[.type] as? FileAttributeType) == .typeSymbolicLink,
            let destination = try? fileManager.destinationOfSymbolicLink(atPath: linkURL.path)
        else {
            return .conflict(linkURL: linkURL)
        }
        let destinationURL = URL(fileURLWithPath: destination, relativeTo: linkURL.deletingLastPathComponent())
            .standardizedFileURL
        let expectedURL = bundledCLIURL.standardizedFileURL
        if destinationURL.path == expectedURL.path {
            return .installed(linkURL: linkURL, targetURL: expectedURL)
        }
        if destinationURL.path.hasSuffix("/Contents/MacOS/ha") {
            return .installedElsewhere(linkURL: linkURL, currentTarget: destinationURL)
        }
        return .conflict(linkURL: linkURL)
    }

    public static func install(
        linkURL: URL = defaultLinkURL,
        bundledCLIURL: URL? = Self.bundledCLIURL(),
        runPrivileged: (@Sendable (String) throws -> Void)? = nil
    ) throws {
        guard let bundledCLIURL else { throw CLIInstallerError.unavailable }
        if case .conflict(let conflictingURL) = status(linkURL: linkURL, bundledCLIURL: bundledCLIURL) {
            throw CLIInstallerError.conflict(conflictingURL)
        }

        let fileManager = FileManager.default
        let parentDir = linkURL.deletingLastPathComponent()
        if canModifyDirectly(directory: parentDir) {
            try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
            if (try? fileManager.attributesOfItem(atPath: linkURL.path)) != nil {
                try fileManager.removeItem(at: linkURL)
            }
            try fileManager.createSymbolicLink(at: linkURL, withDestinationURL: bundledCLIURL.standardizedFileURL)
            return
        }

        let command =
            "mkdir -p \(shellQuote(parentDir.path)) && ln -sfn \(shellQuote(bundledCLIURL.standardizedFileURL.path)) \(shellQuote(linkURL.path))"
        try (runPrivileged ?? runWithAdministratorPrivileges)(command)
    }

    public static func uninstall(
        linkURL: URL = defaultLinkURL,
        bundledCLIURL: URL? = Self.bundledCLIURL(),
        runPrivileged: (@Sendable (String) throws -> Void)? = nil
    ) throws {
        switch status(linkURL: linkURL, bundledCLIURL: bundledCLIURL) {
        case .notInstalled, .unavailable:
            return
        case .conflict(let conflictingURL):
            throw CLIInstallerError.conflict(conflictingURL)
        case .installed, .installedElsewhere:
            break
        }

        let parentDir = linkURL.deletingLastPathComponent()
        if canModifyDirectly(directory: parentDir) {
            try FileManager.default.removeItem(at: linkURL)
            return
        }

        let command = "rm -f \(shellQuote(linkURL.path))"
        try (runPrivileged ?? runWithAdministratorPrivileges)(command)
    }

    private static func canModifyDirectly(directory: URL) -> Bool {
        let fileManager = FileManager.default
        var current = directory.standardizedFileURL
        while !fileManager.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return false }
            current = parent
        }
        return fileManager.isWritableFile(atPath: current.path)
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runWithAdministratorPrivileges(_ shellCommand: String) throws {
        let escaped =
            shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CLIInstallerError.privilegeEscalationFailed(message)
        }
    }
}
