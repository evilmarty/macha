import CryptoKit
import Darwin
import Foundation
import Security

public enum MachaUpdateError: LocalizedError, Equatable, Sendable {
    case notAppBundle
    case appTranslocated
    case destinationNotWritable(String)
    case noUpdateAvailable(String)
    case versionMismatch(requested: String, latest: String)
    case updateInProgress
    case downloadFailed(String)
    case missingDigest
    case digestMismatch(expected: String, actual: String)
    case extractionFailed(String)
    case invalidBundle(String)
    case codeSignatureInvalid(String)
    case signingIdentityMismatch(String)
    case relaunchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notAppBundle:
            "macHA can only self-update when running from an installed macHA.app bundle."
        case .appTranslocated:
            "macHA cannot self-update while running from a translocated location. Move macHA.app to /Applications and relaunch."
        case .destinationNotWritable(let path):
            "Cannot replace macHA at \(path) because the destination is not writable."
        case .noUpdateAvailable(let current):
            "macHA \(current) is already up to date."
        case .versionMismatch(let requested, let latest):
            "Requested macHA version \(requested) does not match latest available version \(latest)."
        case .updateInProgress:
            "A macHA update is already in progress."
        case .downloadFailed(let detail):
            "Failed to download macHA update: \(detail)"
        case .missingDigest:
            "The macHA release archive is missing a SHA-256 checksum."
        case .digestMismatch(let expected, let actual):
            "Downloaded macHA archive checksum mismatch (expected \(expected), got \(actual))."
        case .extractionFailed(let detail):
            "Failed to extract macHA update archive: \(detail)"
        case .invalidBundle(let detail):
            "Extracted macHA update bundle is invalid: \(detail)"
        case .codeSignatureInvalid(let detail):
            "Extracted macHA update failed code signature verification: \(detail)"
        case .signingIdentityMismatch(let detail):
            "Extracted macHA update signing identity does not match the installed app: \(detail)"
        case .relaunchFailed(let detail):
            "Failed to schedule macHA update installation: \(detail)"
        }
    }
}

public struct MachaSigningIdentity: Equatable, Sendable {
    public let teamIdentifier: String?
    public let leafCertificateSHA256: String?
    public let isAdHoc: Bool
    public let signingIdentifier: String?

    public init(
        teamIdentifier: String?,
        leafCertificateSHA256: String?,
        isAdHoc: Bool = false,
        signingIdentifier: String? = nil
    ) {
        self.teamIdentifier = teamIdentifier
        self.leafCertificateSHA256 = leafCertificateSHA256
        self.isAdHoc = isAdHoc
        self.signingIdentifier = signingIdentifier
    }

    public var hasCertificateIdentity: Bool {
        if let team = teamIdentifier, !team.isEmpty { return true }
        if let cert = leafCertificateSHA256, !cert.isEmpty { return true }
        return false
    }

    var displayDescription: String {
        if let team = teamIdentifier, !team.isEmpty { return team }
        if let cert = leafCertificateSHA256, !cert.isEmpty { return cert }
        if isAdHoc { return "ad-hoc(\(signingIdentifier ?? "unknown"))" }
        return "unsigned"
    }

    /// Returns whether a staged update with `self` may replace an installed app with `current`.
    public func matches(_ current: MachaSigningIdentity) -> Bool {
        if let leftTeam = teamIdentifier, !leftTeam.isEmpty,
            let rightTeam = current.teamIdentifier, !rightTeam.isEmpty
        {
            return leftTeam == rightTeam
        }
        if let leftCert = leafCertificateSHA256, !leftCert.isEmpty,
            let rightCert = current.leafCertificateSHA256, !rightCert.isEmpty
        {
            return leftCert == rightCert
        }
        // Allow ad-hoc -> ad-hoc (matching signing identifier) and one-way ad-hoc -> signed upgrades,
        // while blocking signed -> ad-hoc downgrades.
        if current.isAdHoc && !current.hasCertificateIdentity {
            guard let stagedID = signingIdentifier, !stagedID.isEmpty,
                let currentID = current.signingIdentifier, !currentID.isEmpty,
                stagedID == currentID
            else {
                return false
            }
            return isAdHoc || hasCertificateIdentity
        }
        return false
    }
}

public enum MachaCodeSignatureVerifier {
    public static func verify(stagedApp: URL, against currentApp: URL) throws {
        try validateStaticCode(at: stagedApp, label: "staged update")
        try validateStaticCode(at: currentApp, label: "installed app")
        let stagedIdentity = try signingIdentity(at: stagedApp)
        let currentIdentity = try signingIdentity(at: currentApp)
        guard stagedIdentity.matches(currentIdentity) else {
            throw MachaUpdateError.signingIdentityMismatch(
                "expected \(currentIdentity.displayDescription), got \(stagedIdentity.displayDescription)"
            )
        }
    }

    private static func validateStaticCode(at url: URL, label: String) throws {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw MachaUpdateError.codeSignatureInvalid("unable to inspect \(label) (OSStatus \(createStatus))")
        }
        var cfError: Unmanaged<CFError>?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        let checkStatus = SecStaticCodeCheckValidityWithErrors(staticCode, flags, nil, &cfError)
        guard checkStatus == errSecSuccess else {
            let detail = (cfError?.takeRetainedValue() as Error?)?.localizedDescription ?? "OSStatus \(checkStatus)"
            throw MachaUpdateError.codeSignatureInvalid(detail)
        }
    }

    public static func signingIdentity(at url: URL) throws -> MachaSigningIdentity {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw MachaUpdateError.codeSignatureInvalid("unable to read signing info (OSStatus \(createStatus))")
        }
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let infoStatus = SecCodeCopySigningInformation(staticCode, flags, &infoRef)
        guard infoStatus == errSecSuccess, let info = infoRef as? [String: Any] else {
            throw MachaUpdateError.codeSignatureInvalid("unable to copy signing information (OSStatus \(infoStatus))")
        }
        let teamIdentifier = info[kSecCodeInfoTeamIdentifier as String] as? String
        let signingIdentifier = info[kSecCodeInfoIdentifier as String] as? String
        let codeFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let isAdHoc = (codeFlags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        var leafSHA256: String?
        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
            let data = SecCertificateCopyData(leaf) as Data
            leafSHA256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return MachaSigningIdentity(
            teamIdentifier: teamIdentifier,
            leafCertificateSHA256: leafSHA256,
            isAdHoc: isAdHoc,
            signingIdentifier: signingIdentifier
        )
    }
}

public struct StagedMachaUpdate: Sendable {
    public let release: MachaReleaseInfo
    public let targetAppURL: URL
    public let stagingDirectory: URL
    public let stagedAppURL: URL

    public func cleanup() {
        try? FileManager.default.removeItem(at: stagingDirectory)
    }
}

private final class FileDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let progress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var movedFile = false

    init(destinationURL: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.destinationURL = destinationURL
        self.progress = progress
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    private func finish(_ result: Result<Void, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        pending?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
        progress(fraction)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            finish(.failure(MachaUpdateError.downloadFailed("HTTP status \(http.statusCode)")))
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
            lock.withLock { movedFile = true }
            progress(1)
        } catch {
            finish(.failure(MachaUpdateError.downloadFailed(error.localizedDescription)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(MachaUpdateError.downloadFailed(error.localizedDescription)))
            return
        }
        let didMove = lock.withLock { movedFile }
        if didMove {
            finish(.success(()))
        } else {
            finish(.failure(MachaUpdateError.downloadFailed("download completed without producing a file")))
        }
    }
}

public actor MachaUpdater {
    public typealias Download = @Sendable (URL, URL, @escaping @Sendable (Double) -> Void) async throws -> Void
    public typealias VerifySignature = @Sendable (URL, URL) throws -> Void

    static let expectedBundleIdentifier = "app.macha.supervisor"
    static let expectedAppName = "macHA.app"

    private let currentAppURL: @Sendable () -> URL
    private let download: Download
    private let verifySignature: VerifySignature
    private var isUpdating = false

    public init(
        currentAppURL: @escaping @Sendable () -> URL = { Bundle.main.bundleURL },
        download: @escaping Download = MachaUpdater.defaultDownload,
        verifySignature: @escaping VerifySignature = MachaCodeSignatureVerifier.verify
    ) {
        self.currentAppURL = currentAppURL
        self.download = download
        self.verifySignature = verifySignature
    }

    public func validateInstallLocation() throws -> URL {
        let appURL = currentAppURL().standardizedFileURL
        guard appURL.pathExtension == "app" else {
            throw MachaUpdateError.notAppBundle
        }
        if appURL.path.contains("/AppTranslocation/") {
            throw MachaUpdateError.appTranslocated
        }
        let fm = FileManager.default
        let parentURL = appURL.deletingLastPathComponent()
        guard fm.fileExists(atPath: appURL.path),
            fm.isWritableFile(atPath: parentURL.path),
            fm.isWritableFile(atPath: appURL.path)
        else {
            throw MachaUpdateError.destinationNotWritable(appURL.path)
        }
        return appURL
    }

    public func stageUpdate(
        for release: MachaReleaseInfo,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> StagedMachaUpdate {
        guard !isUpdating else {
            throw MachaUpdateError.updateInProgress
        }
        isUpdating = true
        defer { isUpdating = false }

        let targetAppURL = try validateInstallLocation()
        guard let expectedDigest = release.sha256Digest?.lowercased(), expectedDigest.utf8.count == 64 else {
            throw MachaUpdateError.missingDigest
        }

        let fm = FileManager.default
        let stagingDirectory = try fm.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: targetAppURL,
            create: true
        )

        do {
            let archiveURL = stagingDirectory.appendingPathComponent(release.assetName)
            try await download(release.downloadURL, archiveURL, progress)

            let actualDigest = try Self.sha256Hex(of: archiveURL)
            guard actualDigest == expectedDigest else {
                throw MachaUpdateError.digestMismatch(expected: expectedDigest, actual: actualDigest)
            }

            let extractDir = stagingDirectory.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(
                at: extractDir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let extractResult = try await SubprocessRunner.run(
                executable: "/usr/bin/ditto",
                arguments: ["-x", "-k", archiveURL.path, extractDir.path],
                standardOutput: .capture(),
                standardError: .capture(),
                timeout: .seconds(120)
            )
            guard extractResult.exitCode == 0 else {
                let detail = extractResult.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                throw MachaUpdateError.extractionFailed(
                    detail.isEmpty ? "ditto exited with status \(extractResult.exitCode)" : detail)
            }

            let stagedAppURL = extractDir.appendingPathComponent(Self.expectedAppName, isDirectory: true)
            try Self.validateExtractedBundle(at: stagedAppURL, expectedVersion: release.version)
            try verifySignature(stagedAppURL, targetAppURL)

            return StagedMachaUpdate(
                release: release,
                targetAppURL: targetAppURL,
                stagingDirectory: stagingDirectory,
                stagedAppURL: stagedAppURL
            )
        } catch {
            try? fm.removeItem(at: stagingDirectory)
            throw error
        }
    }

    public static func scheduleInstallAndRelaunch(
        _ staged: StagedMachaUpdate,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        relaunchCommand: [String]? = nil
    ) throws {
        // Explicit positional arguments avoid shell interpolation of paths.
        let script = """
            set -eu
            pid="$1"
            target="$2"
            staged="$3"
            staging="$4"
            shift 4

            tries=0
            while kill -0 "$pid" 2>/dev/null; do
                tries=$((tries + 1))
                if [ "$tries" -ge 600 ]; then
                    exit 1
                fi
                sleep 0.1
            done

            backup="${target}.macha-backup.$$"
            mv "$target" "$backup"
            if mv "$staged" "$target"; then
                rm -rf "$backup" "$staging"
            else
                mv "$backup" "$target" || true
                exit 1
            fi

            if [ "$#" -gt 0 ]; then
                "$@" >/dev/null 2>&1 &
            else
                /usr/bin/open -n "$target" >/dev/null 2>&1 &
            fi
            """

        var arguments = [
            "-c", script, "--", String(currentPID), staged.targetAppURL.path,
            staged.stagedAppURL.path, staged.stagingDirectory.path,
        ]
        if let relaunchCommand {
            arguments.append(contentsOf: relaunchCommand)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw MachaUpdateError.relaunchFailed(error.localizedDescription)
        }
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func validateExtractedBundle(at appURL: URL, expectedVersion: String) throws {
        let fm = FileManager.default
        let values = try? appURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isDirectory == true, values?.isSymbolicLink != true else {
            throw MachaUpdateError.invalidBundle("missing \(expectedAppName) directory in archive")
        }
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard fm.fileExists(atPath: plistURL.path),
            let data = try? Data(contentsOf: plistURL),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            throw MachaUpdateError.invalidBundle("missing or unreadable Contents/Info.plist")
        }
        let bundleID = plist["CFBundleIdentifier"] as? String
        guard bundleID == expectedBundleIdentifier else {
            throw MachaUpdateError.invalidBundle("unexpected bundle identifier \(bundleID ?? "nil")")
        }
        guard let rawVersion = plist["CFBundleShortVersionString"] as? String,
            let parsedVersion = MachaVersion(rawVersion),
            let expected = MachaVersion(expectedVersion),
            parsedVersion == expected
        else {
            let found = plist["CFBundleShortVersionString"] as? String ?? "nil"
            throw MachaUpdateError.invalidBundle("version \(found) does not match expected \(expectedVersion)")
        }
    }

    public static func defaultDownload(
        from url: URL,
        to destinationURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let delegate = FileDownloadDelegate(destinationURL: destinationURL, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("macHA/\(MachaVersion.currentAppVersion())", forHTTPHeaderField: "User-Agent")

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.setContinuation(continuation)
            let task = session.downloadTask(with: request)
            task.resume()
        }
    }
}
