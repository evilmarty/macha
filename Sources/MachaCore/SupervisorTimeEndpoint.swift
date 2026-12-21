import CoreFoundation
import Foundation

enum SupervisorTimeError: Error {
    case invalidTimezone
}

actor SupervisorTimeEndpoint {
    typealias ReadTimezone = @Sendable () async -> String
    typealias UpdateTimezone = @Sendable (String) async throws -> Void

    private let readTimezone: ReadTimezone
    private let updateTimezone: UpdateTimezone
    private let now: @Sendable () -> Date
    private let usesNTP: @Sendable () -> Bool
    private let isTimeSynchronized: @Sendable () -> Bool

    init(
        status: SupervisorStatusEndpoint,
        now: @escaping @Sendable () -> Date = { Date() },
        usesNTP: @escaping @Sendable () -> Bool = { true },
        isTimeSynchronized: @escaping @Sendable () -> Bool = { true }
    ) {
        self.readTimezone = { await status.currentTimezone }
        self.updateTimezone = { try await status.setTimezone($0) }
        self.now = now
        self.usesNTP = usesNTP
        self.isTimeSynchronized = isTimeSynchronized
    }

    init(
        readTimezone: @escaping ReadTimezone,
        updateTimezone: @escaping UpdateTimezone,
        now: @escaping @Sendable () -> Date = { Date() },
        usesNTP: @escaping @Sendable () -> Bool = { true },
        isTimeSynchronized: @escaping @Sendable () -> Bool = { true }
    ) {
        self.readTimezone = readTimezone
        self.updateTimezone = updateTimezone
        self.now = now
        self.usesNTP = usesNTP
        self.isTimeSynchronized = isTimeSynchronized
    }

    static func formatISO8601(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.range == nil, request.upload == nil,
            let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil, url.query == nil,
            url.fragment == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid time request")
        }
        switch url.path {
        case "/time/info":
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid time request") }
            return await info()
        case "/time/options":
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return await updateOptions(request)
        default:
            return .error(404, "Not Found")
        }
    }

    private func info() async -> SupervisorHTTPResponse {
        let timezoneName = await readTimezone()
        let localTimeZone = TimeZone(identifier: timezoneName) ?? .gmt
        let currentDate = now()
        return json([
            "result": "ok",
            "data": [
                "timezone": timezoneName,
                "dt_utc": Self.formatISO8601(currentDate, timeZone: .gmt),
                "dt_local": Self.formatISO8601(currentDate, timeZone: localTimeZone),
                "use_ntp": usesNTP(),
                "dt_synchronized": isTimeSynchronized(),
            ],
        ])
    }

    private func updateOptions(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard !request.body.isEmpty,
            let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
            Set(body.keys).isSubset(of: ["timezone", "use_ntp"])
        else {
            return .error(400, "Unsupported time options")
        }
        if let rawUseNTP = body["use_ntp"] {
            guard let number = rawUseNTP as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return .error(400, "Invalid use_ntp option")
            }
            guard number.boolValue == usesNTP() else {
                return .error(400, "Modifying NTP settings is not supported in macHA")
            }
        }
        if let rawTimezone = body["timezone"] {
            guard let name = rawTimezone as? String, TimeZone(identifier: name) != nil else {
                return .error(400, "Invalid timezone")
            }
            do {
                try await updateTimezone(name)
            } catch SupervisorTimeError.invalidTimezone {
                return .error(400, "Invalid timezone")
            } catch {
                UnifiedLogging.supervisor.error("unable to persist time options")
                return .error(500, "Unable to update time options")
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
}
