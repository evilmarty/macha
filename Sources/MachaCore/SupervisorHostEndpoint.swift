import CoreFoundation
import CoreServices
import Darwin
import Foundation

enum HostPowerAction: String, Sendable {
    case reboot
    case shutdown
}

enum HostPowerError: LocalizedError, Sendable {
    case appleEventFailed(HostPowerAction, OSStatus)

    var errorDescription: String? {
        switch self {
        case .appleEventFailed(let action, let status):
            "macOS rejected the host \(action.rawValue) request (OSStatus \(status))."
        }
    }
}

private actor PowerActionGate {
    private var inProgress = false

    func begin() -> Bool {
        guard !inProgress else { return false }
        inProgress = true
        return true
    }

    func finish() {
        inProgress = false
    }
}

struct SupervisorHostEndpoint: Sendable {
    static let defaultIdentifier = "macha"

    private let logs: SupervisorLogEndpoint
    private let bootID: @Sendable () -> String
    private let hostname: @Sendable () -> String
    private let isPowerControlEnabled: @Sendable () async -> Bool
    private let performPowerAction: (@Sendable (HostPowerAction) async throws -> Void)?
    private let powerGate = PowerActionGate()

    init(
        logs: SupervisorLogEndpoint,
        bootID: @escaping @Sendable () -> String = SupervisorHostEndpoint.currentBootID,
        hostname: @escaping @Sendable () -> String = { Host.current().localizedName ?? "macha" },
        isPowerControlEnabled: @escaping @Sendable () async -> Bool = { false },
        performPowerAction: (@Sendable (HostPowerAction) async throws -> Void)? = nil
    ) {
        self.logs = logs
        self.bootID = bootID
        self.hostname = hostname
        self.isPowerControlEnabled = isPowerControlEnabled
        self.performPowerAction = performPowerAction
    }

    static func sendLoginWindowPowerEvent(_ action: HostPowerAction) throws {
        let bundleID = "com.apple.loginwindow"
        var target = AEAddressDesc()
        let targetStatus = bundleID.utf8CString.withUnsafeBufferPointer { buffer in
            AECreateDesc(
                DescType(typeApplicationBundleID),
                buffer.baseAddress,
                max(0, buffer.count - 1),
                &target
            )
        }
        guard targetStatus == noErr else {
            throw HostPowerError.appleEventFailed(action, OSStatus(targetStatus))
        }
        defer { AEDisposeDesc(&target) }

        let eventID: AEEventID = switch action {
        case .reboot: AEEventID(kAERestart)
        case .shutdown: AEEventID(kAEShutDown)
        }
        var event = AppleEvent()
        let createStatus = AECreateAppleEvent(
            AEEventClass(kCoreEventClass),
            eventID,
            &target,
            AEReturnID(kAutoGenerateReturnID),
            AETransactionID(kAnyTransactionID),
            &event
        )
        guard createStatus == noErr else {
            throw HostPowerError.appleEventFailed(action, OSStatus(createStatus))
        }
        defer { AEDisposeDesc(&event) }

        var reply = AppleEvent()
        let sendStatus = AESendMessage(
            &event,
            &reply,
            AESendMode(kAENoReply),
            Int(kAEDefaultTimeout)
        )
        if sendStatus != noErr {
            throw HostPowerError.appleEventFailed(action, sendStatus)
        }
        AEDisposeDesc(&reply)
    }

    static func currentBootID() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else {
            return fallbackBootID
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else {
            return fallbackBootID
        }
        let raw = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let normalized = raw.replacingOccurrences(of: "-", with: "").lowercased()
        return normalized.isEmpty ? fallbackBootID : normalized
    }

    private static let fallbackBootID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.upload == nil,
              let url = URLComponents(string: request.target),
              url.scheme == nil, url.host == nil,
              url.fragment == nil, url.percentEncodedPath == url.path else {
            return .error(400, "Invalid host request")
        }
        let path = url.path
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, parts[0] == "host" else {
            return .error(404, "Not Found")
        }

        if parts.count >= 2, parts[1] == "logs" {
            return handleLogs(parts: parts, request: request, hasQuery: url.query != nil)
        }

        guard request.range == nil, url.query == nil else {
            return .error(400, "Invalid host request")
        }

        switch parts {
        case ["host", "options"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return handleOptions(request)
        case ["host", "reload"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid host reload request") }
            return json(["result": "ok", "data": [:] as [String: Any]])
        case ["host", "reboot"]:
            return await handlePowerAction(.reboot, request: request)
        case ["host", "shutdown"]:
            return await handlePowerAction(.shutdown, request: request)
        case ["host", "services"]:
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid host services request") }
            return json(["result": "ok", "data": ["services": [[String: Any]]()]])
        default:
            if parts.count >= 2, parts[1] == "services" {
                guard request.method == "POST" else { return .error(405, "Method not allowed") }
                return .error(400, "Host service control is not supported on macOS")
            }
            if parts.count >= 2, parts[1] == "disks" {
                return .error(400, "Host disk management is not supported on macOS")
            }
            return .error(404, "Not Found")
        }
    }

    private func handleLogs(parts: [String], request: SupervisorHTTPRequest, hasQuery: Bool) -> SupervisorHTTPResponse {
        // /host/logs, /host/logs/latest, /host/logs/follow
        if parts == ["host", "logs"] || parts == ["host", "logs", "latest"] || parts == ["host", "logs", "follow"] {
            return logs.response(to: request, logPath: "/host/logs")
        }

        // /host/logs/boots
        if parts == ["host", "logs", "boots"] {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard request.range == nil, !hasQuery, validEmptyBody(request.body) else {
                return .error(400, "Invalid host logs request")
            }
            return json(["result": "ok", "data": ["boots": ["0": bootID()]]])
        }

        // /host/logs/identifiers
        if parts == ["host", "logs", "identifiers"] {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard request.range == nil, !hasQuery, validEmptyBody(request.body) else {
                return .error(400, "Invalid host logs request")
            }
            return json(["result": "ok", "data": ["identifiers": [Self.defaultIdentifier]]])
        }

        // /host/logs/identifiers/{id}[/latest|/follow]
        if parts.count >= 4, parts[2] == "identifiers",
           parts.count == 4 || (parts.count == 5 && (parts[4] == "latest" || parts[4] == "follow")) {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            let identifier = parts[3]
            guard identifier == Self.defaultIdentifier else {
                return .error(404, "Log identifier not found")
            }
            return logs.response(to: request, logPath: "/host/logs/identifiers/\(identifier)")
        }

        // /host/logs/boots/{boot}[/latest|/follow]
        if parts.count >= 4, parts[2] == "boots",
           parts.count == 4 || (parts.count == 5 && (parts[4] == "latest" || parts[4] == "follow")) {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            let boot = parts[3]
            guard boot == "0" || boot == bootID() else {
                return .error(400, "Boot ID not found")
            }
            return logs.response(to: request, logPath: "/host/logs/boots/\(boot)")
        }

        // /host/logs/boots/{boot}/identifiers/{id}[/latest|/follow]
        if parts.count >= 6, parts[2] == "boots", parts[4] == "identifiers",
           parts.count == 6 || (parts.count == 7 && (parts[6] == "latest" || parts[6] == "follow")) {
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            let boot = parts[3]
            guard boot == "0" || boot == bootID() else {
                return .error(400, "Boot ID not found")
            }
            let identifier = parts[5]
            guard identifier == Self.defaultIdentifier else {
                return .error(404, "Log identifier not found")
            }
            return logs.response(to: request, logPath: "/host/logs/boots/\(boot)/identifiers/\(identifier)")
        }

        return .error(404, "Not Found")
    }

    private func handleOptions(_ request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard !request.body.isEmpty,
              let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              Set(body.keys).isSubset(of: ["hostname"]) else {
            return .error(400, "Unsupported host options")
        }
        if let rawHostname = body["hostname"] {
            guard let requested = rawHostname as? String, !requested.isEmpty else {
                return .error(400, "Invalid hostname")
            }
            guard requested == hostname() else {
                return .error(400, "Changing the macOS host hostname is not supported in macha")
            }
        }
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func handlePowerAction(_ action: HostPowerAction, request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard validPowerActionBody(request.body) else {
            return .error(400, "Invalid host \(action.rawValue) request")
        }
        guard await isPowerControlEnabled(), let performPowerAction else {
            return .error(400, "Host \(action.rawValue) is disabled in macha Preferences")
        }
        guard await powerGate.begin() else {
            return .error(400, "A host power action is already in progress")
        }
        let gate = powerGate
        Task {
            do {
                try await performPowerAction(action)
            } catch {
                await gate.finish()
                NSLog("macha: host %@ failed: %@", action.rawValue, error.localizedDescription)
            }
        }
        return json(["result": "ok", "data": [:] as [String: Any]])
    }

    private func validPowerActionBody(_ body: Data) -> Bool {
        if body.isEmpty { return true }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        guard Set(object.keys).isSubset(of: ["force"]) else { return false }
        if let force = object["force"] {
            guard let number = force as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return false
            }
        }
        return true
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
}
