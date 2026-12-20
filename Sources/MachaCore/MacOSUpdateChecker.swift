import Foundation

struct MacOSVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    var description: String { formatted }

    var formatted: String {
        if patch > 0 {
            return "macOS \(major).\(minor).\(patch)"
        }
        return "macOS \(major).\(minor)"
    }

    init(major: Int, minor: Int, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init(_ version: OperatingSystemVersion) {
        self.major = version.majorVersion
        self.minor = version.minorVersion
        self.patch = version.patchVersion
    }

    init?(_ raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("macos ") {
            trimmed = String(trimmed.dropFirst("macos ".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        guard let major = Int(parts[0]), major >= 0,
              let minor = Int(parts[1]), minor >= 0 else {
            return nil
        }
        let patch: Int
        if parts.count == 3 {
            guard let parsedPatch = Int(parts[2]), parsedPatch >= 0 else { return nil }
            patch = parsedPatch
        } else {
            patch = 0
        }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    static func < (lhs: MacOSVersion, rhs: MacOSVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidateVersion = MacOSVersion(candidate),
              let currentVersion = MacOSVersion(current) else {
            return false
        }
        return candidateVersion > currentVersion
    }
}

enum MacOSUpdateCheckerError: LocalizedError, Equatable {
    case commandFailed(Int32)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .commandFailed(let status):
            "softwareupdate exited with status \(status)."
        case .timedOut:
            "softwareupdate timed out."
        }
    }
}

actor MacOSUpdateChecker {
    typealias RunSoftwareUpdate = @Sendable ([String]) async throws -> String

    private static let defaultTimeoutSeconds: UInt64 = 30

    private let run: RunSoftwareUpdate
    private let currentVersion: @Sendable () -> OperatingSystemVersion
    private let report: @Sendable (String) -> Void
    private var latestVersion: String?

    init(
        run: @escaping RunSoftwareUpdate = MacOSUpdateChecker.defaultRun,
        currentVersion: @escaping @Sendable () -> OperatingSystemVersion = {
            ProcessInfo.processInfo.operatingSystemVersion
        },
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.run = run
        self.currentVersion = currentVersion
        self.report = report
    }

    func currentLatestVersion() -> String? {
        latestVersion
    }

    @discardableResult
    func refresh(scan: Bool = true) async throws -> String {
        let arguments = scan ? ["--list"] : ["--list", "--no-scan"]
        let output = try await run(arguments)
        let installed = MacOSVersion(currentVersion())
        if let candidate = Self.parseLatestMacOSVersion(from: output), candidate > installed {
            latestVersion = candidate.formatted
        } else {
            latestVersion = installed.formatted
        }
        return latestVersion ?? installed.formatted
    }

    @discardableResult
    func refreshBestEffort(scan: Bool = true) async -> String? {
        do {
            return try await refresh(scan: scan)
        } catch {
            report("Unable to check for macOS updates: \(error.localizedDescription)")
            return latestVersion
        }
    }

    static func parseLatestMacOSVersion(from output: String) -> MacOSVersion? {
        var best: MacOSVersion?
        var currentHeader: String?
        var currentTitle: String?
        var currentVersion: MacOSVersion?

        func finalizeEntry() {
            defer {
                currentHeader = nil
                currentTitle = nil
                currentVersion = nil
            }
            guard let version = currentVersion else { return }
            let identifier = (currentTitle ?? currentHeader ?? "").lowercased()
            guard identifier.hasPrefix("macos ") else { return }
            if let existing = best {
                if version > existing { best = version }
            } else {
                best = version
            }
        }

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("*") {
                finalizeEntry()
                var header = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                if header.lowercased().hasPrefix("label:") {
                    header = String(header.dropFirst("label:".count)).trimmingCharacters(in: .whitespaces)
                }
                currentHeader = header
                continue
            }
            guard currentHeader != nil else { continue }
            for field in trimmed.split(separator: ",") {
                let piece = field.trimmingCharacters(in: .whitespaces)
                guard let colon = piece.firstIndex(of: ":") else { continue }
                let key = piece[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = piece[piece.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if key == "title" {
                    currentTitle = value
                } else if key == "version", let parsed = MacOSVersion(value) {
                    currentVersion = parsed
                }
            }
        }
        finalizeEntry()
        return best
    }

    private static func defaultRun(arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/softwareupdate")
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let state = ContinuationState(continuation: continuation)

                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + .seconds(Int(defaultTimeoutSeconds)))
                timer.setEventHandler {
                    if process.isRunning {
                        process.terminate()
                    }
                    state.resume(throwing: MacOSUpdateCheckerError.timedOut)
                }

                process.terminationHandler = { terminated in
                    timer.cancel()
                    let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                    guard terminated.terminationStatus == 0 else {
                        state.resume(throwing: MacOSUpdateCheckerError.commandFailed(terminated.terminationStatus))
                        return
                    }
                    let outString = String(data: outData, encoding: .utf8) ?? ""
                    let errString = String(data: errData, encoding: .utf8) ?? ""
                    state.resume(returning: outString.isEmpty ? errString : outString)
                }

                do {
                    try process.run()
                    timer.resume()
                } catch {
                    timer.cancel()
                    state.resume(throwing: error)
                }
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }
    }
}

private final class ContinuationState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?

    init(continuation: CheckedContinuation<String, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: String) {
        let cont = take()
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let cont = take()
        cont?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<String, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let cont = continuation
        continuation = nil
        return cont
    }
}
