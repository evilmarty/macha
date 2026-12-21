import CoreFoundation
import Darwin
import Foundation

actor SupervisorResolutionEndpoint {
    struct Issue: Codable, Equatable, Sendable {
        let uuid: String
        let type: String
        let context: String
        let reference: String?

        var json: [String: Any] {
            [
                "uuid": uuid,
                "type": type,
                "context": context,
                "reference": reference ?? NSNull(),
                "reference_extra": NSNull(),
            ]
        }
    }

    struct Suggestion: Codable, Equatable, Sendable {
        let uuid: String
        let type: String
        let context: String
        let reference: String?
        let auto: Bool

        var json: [String: Any] {
            [
                "uuid": uuid,
                "type": type,
                "context": context,
                "reference": reference ?? NSNull(),
                "reference_extra": NSNull(),
                "auto": auto,
            ]
        }
    }

    struct Check: Codable, Equatable, Sendable {
        let slug: String
        var enabled: Bool

        var json: [String: Any] {
            [
                "slug": slug,
                "enabled": enabled,
            ]
        }
    }

    private struct StoredResolution: Codable, Equatable, Sendable {
        var disabledChecks: [String]
    }

    static let defaultUnsupported: [String] = []
    static let defaultCheckSlugs: [String] = ["free_space", "backups", "core_security"]
    static let minimumFreeBytes: Int64 = 1_073_741_824

    private let storageDirectory: URL?
    private let isHealthy: @Sendable () async -> Bool
    private let freeSpaceBytes: @Sendable () async -> Int64?
    private var applySuggestionHandler: (@Sendable (Suggestion) async throws -> Void)?
    private var onIssueEvent: (@Sendable (Data) async -> Void)?
    private var checks: [String: Check]
    private var issues: [String: Issue] = [:]
    private var suggestions: [String: Suggestion] = [:]

    init(
        directory: URL? = nil,
        isHealthy: @escaping @Sendable () async -> Bool = { true },
        freeSpaceBytes: @escaping @Sendable () async -> Int64? = {
            guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityKey]),
                let available = values.volumeAvailableCapacity
            else { return nil }
            return Int64(available)
        },
        applySuggestion: (@Sendable (Suggestion) async throws -> Void)? = nil,
        onIssueEvent: (@Sendable (Data) async -> Void)? = nil
    ) {
        self.storageDirectory = directory
        self.isHealthy = isHealthy
        self.freeSpaceBytes = freeSpaceBytes
        self.applySuggestionHandler = applySuggestion
        self.onIssueEvent = onIssueEvent
        let disabled = Set(directory.flatMap(Self.loadStored)?.disabledChecks ?? [])
        var initialChecks: [String: Check] = [:]
        for slug in Self.defaultCheckSlugs {
            initialChecks[slug] = Check(slug: slug, enabled: !disabled.contains(slug))
        }
        self.checks = initialChecks
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.range == nil, request.upload == nil,
            let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil, url.query == nil,
            url.fragment == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid resolution request")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, parts[0] == "resolution" else {
            return .error(404, "Not Found")
        }

        if parts == ["resolution", "info"] {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid resolution request") }
            return await info()
        }

        if parts == ["resolution", "healthcheck"] {
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid resolution request") }
            return await runHealthcheck()
        }

        if parts.count == 4, parts[1] == "check", parts[3] == "options" {
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return updateCheckOptions(slug: parts[2], request: request)
        }

        if parts.count == 4, parts[1] == "check", parts[3] == "run" {
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid resolution request") }
            return await runCheckEndpoint(slug: parts[2])
        }

        if parts.count == 3, parts[1] == "suggestion" {
            switch request.method {
            case "POST":
                guard validEmptyBody(request.body) else { return .error(400, "Invalid resolution request") }
                return await applySuggestionEndpoint(uuid: parts[2])
            case "DELETE":
                guard validEmptyBody(request.body) else { return .error(400, "Invalid resolution request") }
                return dismissSuggestion(uuid: parts[2])
            default:
                return .error(405, "Method not allowed")
            }
        }

        if parts.count == 4, parts[1] == "issue", parts[3] == "suggestions" {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid resolution request") }
            return suggestionsForIssue(uuid: parts[2])
        }

        if parts.count == 3, parts[1] == "issue" {
            guard request.method == "DELETE" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid resolution request") }
            return dismissIssue(uuid: parts[2])
        }

        return .error(404, "Not Found")
    }

    @discardableResult
    func addIssue(type: String, context: String, reference: String? = nil) -> Issue {
        if let existing = issues.values.first(where: {
            $0.type == type && $0.context == context && $0.reference == reference
        }) {
            return existing
        }
        let issue = Issue(
            uuid: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            type: type,
            context: context,
            reference: reference
        )
        issues[issue.uuid] = issue
        return issue
    }

    @discardableResult
    func addSuggestion(type: String, context: String, reference: String? = nil, auto: Bool = false) -> Suggestion {
        if let existing = suggestions.values.first(where: {
            $0.type == type && $0.context == context && $0.reference == reference
        }) {
            return existing
        }
        let suggestion = Suggestion(
            uuid: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            type: type,
            context: context,
            reference: reference,
            auto: auto
        )
        suggestions[suggestion.uuid] = suggestion
        return suggestion
    }

    func setApplySuggestionHandler(_ handler: (@Sendable (Suggestion) async throws -> Void)?) {
        applySuggestionHandler = handler
    }

    func setOnIssueEvent(_ handler: (@Sendable (Data) async -> Void)?) {
        onIssueEvent = handler
    }

    func isCoreRestartRequired() -> Bool {
        issues.values.contains { $0.type == "docker_config" && $0.context == "core" }
    }

    func pendingRestartAppSlugs() -> Set<String> {
        Set(
            issues.values
                .filter { $0.type == "docker_config" && $0.context == "addon" }
                .compactMap(\.reference)
        )
    }

    func markRestartRequired(core: Bool, appSlugs: Set<String>) async {
        guard core || !appSlugs.isEmpty else { return }
        var changed: [Issue] = []
        if core {
            changed.append(addIssue(type: "docker_config", context: "core", reference: nil))
        }
        for slug in appSlugs.sorted() {
            changed.append(addIssue(type: "docker_config", context: "addon", reference: slug))
        }
        let systemIssue = addIssue(type: "docker_config", context: "system", reference: nil)
        _ = addSuggestion(type: "execute_rebuild", context: "system", reference: nil, auto: false)
        changed.append(systemIssue)
        for issue in changed {
            await emitIssueEvent("issue_changed", issue: issue)
        }
    }

    func clearCoreRestartRequired() async {
        await removeMatchingDockerConfigIssues { $0.context == "core" }
    }

    func clearAppRestartRequired(slug: String) async {
        await removeMatchingDockerConfigIssues { $0.context == "addon" && $0.reference == slug }
    }

    private func removeMatchingDockerConfigIssues(_ predicate: (Issue) -> Bool) async {
        let removed = issues.values.filter { $0.type == "docker_config" && predicate($0) }
        guard !removed.isEmpty else { return }
        for issue in removed {
            issues.removeValue(forKey: issue.uuid)
            await emitIssueEvent("issue_removed", issue: issue)
        }
        let hasRemainingComponents = issues.values.contains {
            $0.type == "docker_config" && ($0.context == "core" || $0.context == "addon")
        }
        if !hasRemainingComponents {
            let systemIssues = issues.values.filter { $0.type == "docker_config" && $0.context == "system" }
            for issue in systemIssues {
                issues.removeValue(forKey: issue.uuid)
                await emitIssueEvent("issue_removed", issue: issue)
            }
            suggestions = suggestions.filter {
                !($0.value.type == "execute_rebuild" && $0.value.context == "system")
            }
        }
    }

    private func emitIssueEvent(_ event: String, issue: Issue) async {
        guard let onIssueEvent else { return }
        var payload = issue.json
        if event == "issue_changed" {
            let matching = suggestions.values
                .filter { $0.context == issue.context && $0.reference == issue.reference }
                .sorted { $0.uuid < $1.uuid }
                .map(\.json)
            payload["suggestions"] = matching
        }
        let body: [String: Any] = [
            "operation": "event",
            "data": [
                "event": event,
                "data": payload,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        await onIssueEvent(data)
    }

    private func info() async -> SupervisorHTTPResponse {
        let healthy = await isHealthy()
        let sortedIssues = issues.values.sorted { $0.uuid < $1.uuid }.map(\.json)
        let sortedChecks = Self.defaultCheckSlugs.compactMap { checks[$0]?.json }
        let sortedSuggestions = suggestions.values.sorted { $0.uuid < $1.uuid }.map(\.json)
        return json([
            "result": "ok",
            "data": [
                "unsupported": Self.defaultUnsupported,
                "unhealthy": healthy ? [String]() : ["supervisor"],
                "issues": sortedIssues,
                "checks": sortedChecks,
                "suggestions": sortedSuggestions,
            ],
        ])
    }

    private func updateCheckOptions(slug: String, request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard var check = checks[slug] else {
            return .error(404, "Check not found")
        }
        guard !request.body.isEmpty,
            let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
            Set(body.keys).isSubset(of: ["enabled"])
        else {
            return .error(400, "Invalid check options")
        }
        if let rawEnabled = body["enabled"] {
            guard let number = rawEnabled as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return .error(400, "Invalid enabled value")
            }
            check.enabled = number.boolValue
            checks[slug] = check
            persist()
        }
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func runCheckEndpoint(slug: String) async -> SupervisorHTTPResponse {
        guard checks[slug] != nil else {
            return .error(404, "Check not found")
        }
        await runCheck(slug: slug)
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func runHealthcheck() async -> SupervisorHTTPResponse {
        for slug in Self.defaultCheckSlugs where checks[slug]?.enabled == true {
            await runCheck(slug: slug)
        }
        _ = await isHealthy()
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func runCheck(slug: String) async {
        switch slug {
        case "free_space":
            if let free = await freeSpaceBytes(), free < Self.minimumFreeBytes {
                _ = addIssue(type: "free_space", context: "system", reference: nil)
            } else {
                issues = issues.filter { !($0.value.type == "free_space" && $0.value.context == "system") }
            }
        default:
            break
        }
    }

    private func applySuggestionEndpoint(uuid: String) async -> SupervisorHTTPResponse {
        guard let suggestion = suggestions[uuid] else {
            return .error(404, "Suggestion not found")
        }
        if let applySuggestionHandler {
            do {
                try await applySuggestionHandler(suggestion)
            } catch {
                return .error(500, "Failed to apply suggestion")
            }
        }
        suggestions.removeValue(forKey: uuid)
        if suggestion.type == "execute_rebuild", suggestion.context == "system" {
            let removed = issues.values.filter { $0.type == "docker_config" }
            for issue in removed {
                issues.removeValue(forKey: issue.uuid)
                await emitIssueEvent("issue_removed", issue: issue)
            }
        } else {
            issues = issues.filter {
                !($0.value.context == suggestion.context && $0.value.reference == suggestion.reference)
            }
        }
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func dismissSuggestion(uuid: String) -> SupervisorHTTPResponse {
        guard suggestions.removeValue(forKey: uuid) != nil else {
            return .error(404, "Suggestion not found")
        }
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func suggestionsForIssue(uuid: String) -> SupervisorHTTPResponse {
        guard let issue = issues[uuid] else {
            return .error(404, "Issue not found")
        }
        let matching = suggestions.values
            .filter { $0.context == issue.context && $0.reference == issue.reference }
            .sorted { $0.uuid < $1.uuid }
            .map(\.json)
        return json(["result": "ok", "data": ["suggestions": matching]])
    }

    private func dismissIssue(uuid: String) -> SupervisorHTTPResponse {
        guard let removed = issues.removeValue(forKey: uuid) else {
            return .error(404, "Issue not found")
        }
        let stillHasMatchingIssue = issues.values.contains {
            $0.context == removed.context && $0.reference == removed.reference
        }
        if !stillHasMatchingIssue {
            suggestions = suggestions.filter {
                !($0.value.context == removed.context && $0.value.reference == removed.reference)
            }
        }
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func validEmptyBody(_ body: Data) -> Bool {
        if body.isEmpty { return true }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return object.isEmpty
    }

    private func json(_ object: [String: Any]) -> SupervisorHTTPResponse {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return .error(500, "Failed to encode response")
        }
        return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: data)
    }

    private func persist() {
        guard let directory = storageDirectory else { return }
        let disabled = checks.values.filter { !$0.enabled }.map(\.slug).sorted()
        do {
            let data = try JSONEncoder().encode(StoredResolution(disabledChecks: disabled))
            try Self.savePrivateFile(data, named: "resolution.json", in: directory)
        } catch {
            UnifiedLogging.supervisor.error("unable to save resolution state")
        }
    }

    private static func loadStored(in directory: URL) -> StoredResolution? {
        guard let data = readPrivateFile(named: "resolution.json", in: directory) else { return nil }
        return try? JSONDecoder().decode(StoredResolution.self, from: data)
    }

    private static func readPrivateFile(named name: String, in directory: URL) -> Data? {
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return nil }
        defer { close(dirFD) }
        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0, dirStat.st_uid == getuid(), dirStat.st_mode & 0o077 == 0 else { return nil }
        let fileFD = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileFD >= 0 else { return nil }
        defer { close(fileFD) }
        var fileStat = stat()
        guard fstat(fileFD, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFREG,
            fileStat.st_uid == getuid(), fileStat.st_mode & 0o077 == 0
        else { return nil }
        let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: false)
        return try? handle.readToEnd()
    }

    private static func savePrivateFile(_ data: Data, named name: String, in directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(dirFD) }
        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0, dirStat.st_uid == getuid(), dirStat.st_mode & 0o077 == 0 else {
            throw POSIXError(.EACCES)
        }
        let tempName = ".\(name).\(UUID().uuidString).tmp"
        let fileFD = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fileFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var unlinked = false
        defer {
            close(fileFD)
            if !unlinked { _ = unlinkat(dirFD, tempName, 0) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = write(fileFD, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += n
            }
        }
        guard fcntl(fileFD, F_FULLFSYNC) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard renameat(dirFD, tempName, dirFD, name) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        unlinked = true
        _ = fsync(dirFD)
    }
}
