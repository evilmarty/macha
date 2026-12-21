import Foundation

public struct MachaVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public enum PrereleaseKind: Int, Comparable, Hashable, Sendable {
        case dev = 0
        case alpha = 1
        case beta = 2
        case rc = 3

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public struct Prerelease: Comparable, Equatable, Hashable, Sendable {
        public let kind: PrereleaseKind
        public let number: UInt64

        public init(kind: PrereleaseKind, number: UInt64) {
            self.kind = kind
            self.number = number
        }

        public static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            return lhs.number < rhs.number
        }
    }

    public static let fallbackVersionString = "0.1.0"

    public let major: UInt64
    public let minor: UInt64
    public let patch: UInt64
    public let prerelease: Prerelease?
    public let rawValue: String

    public var description: String { rawValue }
    public var isPrerelease: Bool { prerelease != nil }

    public init(major: UInt64, minor: UInt64, patch: UInt64, prerelease: Prerelease? = nil, rawValue: String? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
        self.rawValue = rawValue ?? "\(major).\(minor).\(patch)"
    }

    public init?(_ raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else { return nil }
        let pattern = #"^([0-9]+)\.([0-9]+)\.([0-9]+)(?:-(dev|alpha|beta|rc)(?:\.?([0-9]+))?)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
            let majorRange = Range(match.range(at: 1), in: trimmed),
            let minorRange = Range(match.range(at: 2), in: trimmed),
            let patchRange = Range(match.range(at: 3), in: trimmed),
            let major = UInt64(trimmed[majorRange]),
            let minor = UInt64(trimmed[minorRange]),
            let patch = UInt64(trimmed[patchRange])
        else {
            return nil
        }
        let prerelease: Prerelease?
        if let kindRange = Range(match.range(at: 4), in: trimmed) {
            let kind: PrereleaseKind
            switch trimmed[kindRange] {
            case "dev": kind = .dev
            case "alpha": kind = .alpha
            case "beta": kind = .beta
            case "rc": kind = .rc
            default: return nil
            }
            let number: UInt64
            if let numRange = Range(match.range(at: 5), in: trimmed) {
                guard let parsedNumber = UInt64(trimmed[numRange]) else { return nil }
                number = parsedNumber
            } else {
                number = 0
            }
            prerelease = Prerelease(kind: kind, number: number)
        } else {
            prerelease = nil
        }
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
        self.rawValue = trimmed
    }

    public static func < (lhs: MachaVersion, rhs: MachaVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (nil, .some): return false
        case (.some, nil): return true
        case (.some(let left), .some(let right)): return left < right
        }
    }

    public static func == (lhs: MachaVersion, rhs: MachaVersion) -> Bool {
        lhs.major == rhs.major && lhs.minor == rhs.minor && lhs.patch == rhs.patch && lhs.prerelease == rhs.prerelease
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(major)
        hasher.combine(minor)
        hasher.combine(patch)
        hasher.combine(prerelease)
    }

    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidateVersion = MachaVersion(candidate),
            let currentVersion = MachaVersion(current)
        else {
            return false
        }
        return candidateVersion > currentVersion
    }

    public static func currentAppVersion(bundle: Bundle = .main, fallback: String = fallbackVersionString) -> String {
        guard let raw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            let parsed = MachaVersion(raw)
        else {
            return fallback
        }
        return parsed.rawValue
    }
}

public struct MachaReleaseInfo: Equatable, Hashable, Sendable {
    public let version: String
    public let tag: String
    public let assetName: String
    public let downloadURL: URL
    public let sha256Digest: String?
    public let releaseNotesURL: URL?
    public let isPrerelease: Bool

    public init(
        version: String,
        tag: String,
        assetName: String,
        downloadURL: URL,
        sha256Digest: String? = nil,
        releaseNotesURL: URL? = nil,
        isPrerelease: Bool = false
    ) {
        self.version = version
        self.tag = tag
        self.assetName = assetName
        self.downloadURL = downloadURL
        self.sha256Digest = sha256Digest
        self.releaseNotesURL = releaseNotesURL
        self.isPrerelease = isPrerelease
    }
}

enum MachaUpdateCheckerError: LocalizedError, Equatable {
    case invalidChannel(String)
    case httpStatus(Int)
    case invalidPayload
    case noEligibleRelease
    case missingAsset(String)

    var errorDescription: String? {
        switch self {
        case .invalidChannel(let channel): "Unsupported Supervisor channel: \(channel)."
        case .httpStatus(let code): "macHA release check failed with HTTP status \(code)."
        case .invalidPayload: "GitHub Releases metadata for macHA is invalid."
        case .noEligibleRelease: "No eligible macHA release was found."
        case .missingAsset(let name): "macHA release is missing expected archive asset \(name)."
        }
    }
}

actor MachaUpdateChecker {
    struct FetchResponse: Sendable {
        let statusCode: Int
        let data: Data
        let etag: String?

        init(statusCode: Int, data: Data, etag: String? = nil) {
            self.statusCode = statusCode
            self.data = data
            self.etag = etag
        }
    }

    typealias Fetch = @Sendable (URL, String?) async throws -> FetchResponse

    static let defaultRepository = "evilmarty/macha"
    private static let supportedChannels: Set<String> = ["stable", "beta", "dev"]

    private let repository: String
    private let fetch: Fetch
    private let report: @Sendable (String) -> Void
    private var latestRelease: MachaReleaseInfo?
    private var lastCheckedChannel: String?
    private var cachedETag: String?

    init(
        repository: String = MachaUpdateChecker.defaultRepository,
        fetch: @escaping Fetch = MachaUpdateChecker.defaultFetch,
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.repository = repository
        self.fetch = fetch
        self.report = report
    }

    static func releasesURL(for channel: String, repository: String = defaultRepository) -> URL? {
        guard supportedChannels.contains(channel) else { return nil }
        switch channel {
        case "stable":
            return URL(string: "https://api.github.com/repos/\(repository)/releases/latest")
        case "beta", "dev":
            return URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=20")
        default:
            return nil
        }
    }

    static func expectedAssetName(for version: String) -> String {
        "macHA-\(version).zip"
    }

    static func parseSHA256Digest(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("sha256:") else { return nil }
        let hex = String(trimmed.dropFirst("sha256:".count)).lowercased()
        guard hex.utf8.count == 64,
            hex.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) })
        else {
            return nil
        }
        return hex
    }

    static func parseLatestRelease(from data: Data, channel: String) throws -> MachaReleaseInfo {
        guard supportedChannels.contains(channel) else {
            throw MachaUpdateCheckerError.invalidChannel(channel)
        }
        let jsonObject = try? JSONSerialization.jsonObject(with: data)
        switch channel {
        case "stable":
            guard let object = jsonObject as? [String: Any] else {
                throw MachaUpdateCheckerError.invalidPayload
            }
            guard let release = try parseReleaseObject(object, allowPrerelease: false) else {
                throw MachaUpdateCheckerError.noEligibleRelease
            }
            return release.info
        case "beta", "dev":
            guard let array = jsonObject as? [[String: Any]] else {
                throw MachaUpdateCheckerError.invalidPayload
            }
            var best: (version: MachaVersion, info: MachaReleaseInfo)?
            for object in array {
                guard let parsed = try? parseReleaseObject(object, allowPrerelease: true) else {
                    continue
                }
                if let currentBest = best {
                    if parsed.version > currentBest.version {
                        best = parsed
                    }
                } else {
                    best = parsed
                }
            }
            guard let best else {
                throw MachaUpdateCheckerError.noEligibleRelease
            }
            return best.info
        default:
            throw MachaUpdateCheckerError.invalidChannel(channel)
        }
    }

    private static func parseReleaseObject(
        _ object: [String: Any],
        allowPrerelease: Bool
    ) throws -> (version: MachaVersion, info: MachaReleaseInfo)? {
        let isDraft = (object["draft"] as? Bool) ?? false
        if isDraft { return nil }
        let isPrerelease = (object["prerelease"] as? Bool) ?? false
        if isPrerelease && !allowPrerelease { return nil }

        guard let tagName = object["tag_name"] as? String,
            let parsedVersion = MachaVersion(tagName)
        else {
            throw MachaUpdateCheckerError.invalidPayload
        }
        if parsedVersion.isPrerelease && !allowPrerelease {
            return nil
        }

        let expectedAsset = expectedAssetName(for: parsedVersion.rawValue)
        guard let assets = object["assets"] as? [[String: Any]] else {
            throw MachaUpdateCheckerError.missingAsset(expectedAsset)
        }
        guard let matchingAsset = assets.first(where: { ($0["name"] as? String) == expectedAsset }),
            let rawDownloadURL = matchingAsset["browser_download_url"] as? String,
            let downloadURL = URL(string: rawDownloadURL),
            downloadURL.scheme?.lowercased() == "https",
            downloadURL.host != nil
        else {
            throw MachaUpdateCheckerError.missingAsset(expectedAsset)
        }

        let sha256Digest = parseSHA256Digest(matchingAsset["digest"] as? String)
        let releaseNotesURL = (object["html_url"] as? String)
            .flatMap(URL.init(string:))
            .flatMap { $0.scheme?.lowercased() == "https" && $0.host != nil ? $0 : nil }

        let info = MachaReleaseInfo(
            version: parsedVersion.rawValue,
            tag: tagName,
            assetName: expectedAsset,
            downloadURL: downloadURL,
            sha256Digest: sha256Digest,
            releaseNotesURL: releaseNotesURL,
            isPrerelease: isPrerelease || parsedVersion.isPrerelease
        )
        return (parsedVersion, info)
    }

    func currentLatestRelease() -> MachaReleaseInfo? {
        latestRelease
    }

    func currentLatestVersion() -> String? {
        latestRelease?.version
    }

    @discardableResult
    func refresh(channel: String) async throws -> MachaReleaseInfo {
        guard let url = Self.releasesURL(for: channel, repository: repository) else {
            throw MachaUpdateCheckerError.invalidChannel(channel)
        }
        let etagToSend = (lastCheckedChannel == channel) ? cachedETag : nil
        do {
            let response = try await fetch(url, etagToSend)
            if response.statusCode == 304 {
                guard lastCheckedChannel == channel, let cached = latestRelease else {
                    throw MachaUpdateCheckerError.invalidPayload
                }
                if let etag = response.etag {
                    cachedETag = etag
                }
                return cached
            }
            guard response.statusCode == 200 else {
                throw MachaUpdateCheckerError.httpStatus(response.statusCode)
            }
            let release = try Self.parseLatestRelease(from: response.data, channel: channel)
            latestRelease = release
            lastCheckedChannel = channel
            cachedETag = response.etag
            return release
        } catch {
            if lastCheckedChannel != channel {
                latestRelease = nil
                cachedETag = nil
            }
            throw error
        }
    }

    @discardableResult
    func refreshBestEffort(channel: String) async -> MachaReleaseInfo? {
        do {
            return try await refresh(channel: channel)
        } catch {
            report("Unable to check for macHA updates: \(error.localizedDescription)")
            return latestRelease
        }
    }

    private static func defaultFetch(_ url: URL, ifNoneMatch: String?) async throws -> FetchResponse {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("macHA/\(MachaVersion.currentAppVersion())", forHTTPHeaderField: "User-Agent")
        if let ifNoneMatch {
            request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MachaUpdateCheckerError.invalidPayload
        }
        return FetchResponse(
            statusCode: http.statusCode,
            data: data,
            etag: http.value(forHTTPHeaderField: "ETag")
        )
    }
}
