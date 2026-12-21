import Foundation

struct CoreVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    enum PrereleaseKind: Int, Comparable, Hashable, Sendable {
        case dev = 0
        case alpha = 1
        case beta = 2
        case rc = 3

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    struct Prerelease: Comparable, Equatable, Hashable, Sendable {
        let kind: PrereleaseKind
        let number: UInt64

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            return lhs.number < rhs.number
        }
    }

    static let minimumSupported = CoreVersion(major: 2026, minor: 12, patch: 0)
    static let minimumSupportedString = "2026.12.0"

    let major: UInt64
    let minor: UInt64
    let patch: UInt64
    let prerelease: Prerelease?
    let rawValue: String

    var description: String { rawValue }

    var isSupported: Bool {
        self >= Self.minimumSupported
    }

    init(major: UInt64, minor: UInt64, patch: UInt64, prerelease: Prerelease? = nil, rawValue: String? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
        self.rawValue = rawValue ?? "\(major).\(minor).\(patch)"
    }

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else { return nil }
        let pattern = #"^([0-9]+)\.([0-9]+)\.([0-9]+)(?:(\.dev|a|b|rc)([0-9]+))?$"#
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
        if let kindRange = Range(match.range(at: 4), in: trimmed),
            let numRange = Range(match.range(at: 5), in: trimmed),
            let number = UInt64(trimmed[numRange])
        {
            let kind: PrereleaseKind
            switch trimmed[kindRange] {
            case ".dev": kind = .dev
            case "a": kind = .alpha
            case "b": kind = .beta
            case "rc": kind = .rc
            default: return nil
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

    static func < (lhs: CoreVersion, rhs: CoreVersion) -> Bool {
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

    static func == (lhs: CoreVersion, rhs: CoreVersion) -> Bool {
        lhs.major == rhs.major && lhs.minor == rhs.minor && lhs.patch == rhs.patch && lhs.prerelease == rhs.prerelease
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(major)
        hasher.combine(minor)
        hasher.combine(patch)
        hasher.combine(prerelease)
    }

    static func isSupported(_ raw: String) -> Bool {
        guard let version = CoreVersion(raw) else { return false }
        return version.isSupported
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidateVersion = CoreVersion(candidate),
            let currentVersion = CoreVersion(current)
        else {
            return false
        }
        return candidateVersion > currentVersion
    }
}

enum CoreUpdateCheckerError: LocalizedError, Equatable {
    case invalidChannel(String)
    case httpStatus(Int)
    case invalidPayload
    case unsupportedVersion(String)

    var errorDescription: String? {
        switch self {
        case .invalidChannel(let channel): "Unsupported Supervisor channel: \(channel)."
        case .httpStatus(let code): "Version check failed with HTTP status \(code)."
        case .invalidPayload: "Home Assistant version metadata is invalid."
        case .unsupportedVersion(let version):
            "Home Assistant Core \(version) is below the minimum supported version \(CoreVersion.minimumSupportedString)."
        }
    }
}

actor CoreUpdateChecker {
    typealias Fetch = @Sendable (URL) async throws -> Data

    static let defaultImageRepository = "ghcr.io/home-assistant/home-assistant"
    private static let supportedChannels: Set<String> = ["stable", "beta", "dev"]

    private let fetch: Fetch
    private let report: @Sendable (String) -> Void
    private var latestVersion: String?
    private var lastCheckedChannel: String?
    private var lastCheckSucceeded = false

    init(
        fetch: @escaping Fetch = CoreUpdateChecker.defaultFetch,
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.fetch = fetch
        self.report = report
    }

    static func imageReference(for version: String, repository: String = defaultImageRepository) -> String {
        let base = repository.split(separator: ":", maxSplits: 1).first.map(String.init) ?? defaultImageRepository
        return "\(base):\(version)"
    }

    static func versionURL(for channel: String) -> URL? {
        guard supportedChannels.contains(channel) else { return nil }
        return URL(string: "https://version.home-assistant.io/\(channel).json")
    }

    static func parseLatestCoreVersion(from data: Data) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let homeassistant = object["homeassistant"] as? [String: Any],
            let version = homeassistant["default"] as? String
        else {
            throw CoreUpdateCheckerError.invalidPayload
        }
        guard let parsed = CoreVersion(version) else {
            throw CoreUpdateCheckerError.invalidPayload
        }
        guard parsed.isSupported else {
            throw CoreUpdateCheckerError.unsupportedVersion(parsed.rawValue)
        }
        return parsed.rawValue
    }

    func currentLatestVersion() -> String? {
        latestVersion
    }

    func internetAvailable() -> Bool {
        lastCheckSucceeded
    }

    @discardableResult
    func refresh(channel: String) async throws -> String {
        guard let url = Self.versionURL(for: channel) else {
            throw CoreUpdateCheckerError.invalidChannel(channel)
        }
        do {
            let data = try await fetch(url)
            let version = try Self.parseLatestCoreVersion(from: data)
            latestVersion = version
            lastCheckedChannel = channel
            lastCheckSucceeded = true
            return version
        } catch {
            if lastCheckedChannel != channel {
                latestVersion = nil
            }
            lastCheckSucceeded = false
            throw error
        }
    }

    @discardableResult
    func refreshBestEffort(channel: String) async -> String? {
        do {
            return try await refresh(channel: channel)
        } catch {
            report("Unable to check for Home Assistant Core updates: \(error.localizedDescription)")
            return latestVersion
        }
    }

    private static func defaultFetch(_ url: URL) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw CoreUpdateCheckerError.invalidPayload
        }
        guard http.statusCode == 200 else {
            throw CoreUpdateCheckerError.httpStatus(http.statusCode)
        }
        return data
    }
}
