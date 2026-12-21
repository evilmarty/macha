import CoreFoundation
import Foundation

enum SupervisorCoreControlError: Error, Sendable {
    case alreadyRunning
    case notRunning
    case unsupported(String)
}

struct CoreSocketInfo: Equatable, Sendable {
    let path: String
    let type: String

    var json: [String: Any] {
        ["path": path, "type": type]
    }
}

struct SupervisorCoreControlEndpoint: Sendable {
    let checkState: SupervisorHTTPTransport.Handler?
    let start: @Sendable () async throws -> Void
    let stop: @Sendable () async throws -> Void
    let rebuild: @Sendable (Bool) async throws -> Void
    let update: (@Sendable (String?, Bool) async throws -> Void)?
    let stats: @Sendable () async throws -> SupervisorAppStats
    let sockets: @Sendable () async throws -> [CoreSocketInfo]
    let report: @Sendable (String) -> Void

    init(
        checkState: SupervisorHTTPTransport.Handler? = nil,
        start: @escaping @Sendable () async throws -> Void,
        stop: @escaping @Sendable () async throws -> Void,
        rebuild: @escaping @Sendable (Bool) async throws -> Void,
        update: (@Sendable (String?, Bool) async throws -> Void)? = nil,
        stats: @escaping @Sendable () async throws -> SupervisorAppStats = { .zero },
        sockets: @escaping @Sendable () async throws -> [CoreSocketInfo] = { [] },
        report: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.checkState = checkState
        self.start = start
        self.stop = stop
        self.rebuild = rebuild
        self.update = update
        self.stats = stats
        self.sockets = sockets
        self.report = report
    }

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) async
        -> SupervisorHTTPResponse
    {
        guard let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil,
            url.percentEncodedPath == url.path,
            url.query == nil
        else {
            return .error(400, "Invalid Core request")
        }
        switch url.path {
        case "/core/start":
            return await handleStart(request)
        case "/core/stop":
            return await handleStop(request)
        case "/core/rebuild":
            return await handleRebuild(request)
        case "/core/update":
            return await handleUpdate(request)
        case "/core/stats":
            return await handleStats(request, version: version)
        case "/core/sockets":
            return await handleSockets(request)
        default:
            return .error(404, "Not Found")
        }
    }

    private func handleStart(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.range == nil, request.upload == nil, request.body.isEmpty || emptyObject else {
            return .error(400, "Invalid Core start request")
        }
        report("Core start requested.")
        do {
            try await start()
            report("Core start completed.")
            return Self.ok([:])
        } catch SupervisorCoreControlError.alreadyRunning {
            return .error(400, "Home Assistant Core is already running")
        } catch SupervisorJobError.busy {
            report("Core start rejected: another operation is running.")
            return .error(409, "Another operation is running")
        } catch SupervisorJobError.recoveryRequired {
            report("Core start rejected: recovery is required.")
            return .error(409, "An interrupted operation requires attention")
        } catch {
            report("Core start failed.")
            return .error(500, "Unable to start Home Assistant")
        }
    }

    private func handleStop(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil else {
            return .error(400, "Invalid Core stop request")
        }
        var force = false
        if !request.body.isEmpty {
            guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                object.keys.allSatisfy({ $0 == "force" })
            else {
                return .error(400, "Invalid Core stop request")
            }
            if let value = object["force"] {
                guard let bool = Self.strictBool(value) else {
                    return .error(400, "Invalid Core stop request")
                }
                force = bool
            }
        }
        if !force, let checkState, await isOfflineDatabaseMigrationInProgress(checkState) {
            report("Core stop rejected: offline database migration in progress.")
            return .error(400, "Offline database migration in progress, try again after it has completed")
        }
        report("Core stop requested.")
        do {
            try await stop()
            report("Core stop completed.")
            return Self.ok([:])
        } catch SupervisorCoreControlError.notRunning {
            return .error(400, "Home Assistant Core is not running")
        } catch SupervisorJobError.busy {
            report("Core stop rejected: another operation is running.")
            return .error(409, "Another operation is running")
        } catch SupervisorJobError.recoveryRequired {
            report("Core stop rejected: recovery is required.")
            return .error(409, "An interrupted operation requires attention")
        } catch {
            report("Core stop failed.")
            return .error(500, "Unable to stop Home Assistant")
        }
    }

    private func handleRebuild(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil else {
            return .error(400, "Invalid Core rebuild request")
        }
        var safeMode = false
        var force = false
        if !request.body.isEmpty {
            guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                object.keys.allSatisfy({ ["safe_mode", "force"].contains($0) })
            else {
                return .error(400, "Invalid Core rebuild request")
            }
            if let value = object["safe_mode"] {
                guard let bool = Self.strictBool(value) else {
                    return .error(400, "Invalid Core rebuild request")
                }
                safeMode = bool
            }
            if let value = object["force"] {
                guard let bool = Self.strictBool(value) else {
                    return .error(400, "Invalid Core rebuild request")
                }
                force = bool
            }
        }
        if !force, let checkState, await isOfflineDatabaseMigrationInProgress(checkState) {
            report("Core rebuild rejected: offline database migration in progress.")
            return .error(400, "Offline database migration in progress, try again after it has completed")
        }
        report(safeMode ? "Core safe mode rebuild requested." : "Core rebuild requested.")
        do {
            try await rebuild(safeMode)
            report("Core rebuild completed.")
            return Self.ok([:])
        } catch SupervisorJobError.busy {
            report("Core rebuild rejected: another operation is running.")
            return .error(409, "Another operation is running")
        } catch SupervisorJobError.recoveryRequired {
            report("Core rebuild rejected: recovery is required.")
            return .error(409, "An interrupted operation requires attention")
        } catch {
            report("Core rebuild failed.")
            return .error(500, "Unable to rebuild Home Assistant")
        }
    }

    private func handleUpdate(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil else {
            return .error(400, "Invalid Core update request")
        }
        var targetVersion: String?
        var backup = false
        if !request.body.isEmpty {
            guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                object.keys.allSatisfy({ ["version", "backup"].contains($0) })
            else {
                return .error(400, "Invalid Core update request")
            }
            if let value = object["version"] {
                guard let str = value as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .error(400, "Invalid Core update version")
                }
                targetVersion = str
            }
            if let value = object["backup"] {
                guard let bool = Self.strictBool(value) else {
                    return .error(400, "Invalid Core update backup option")
                }
                backup = bool
            }
        }
        guard let update else {
            return .error(400, "Core updates are not available in macHA")
        }
        if let checkState, await isOfflineDatabaseMigrationInProgress(checkState) {
            report("Core update rejected: offline database migration in progress.")
            return .error(400, "Offline database migration in progress, try again after it has completed")
        }
        report("Core update requested.")
        do {
            try await update(targetVersion, backup)
            report("Core update completed.")
            return Self.ok([:])
        } catch SupervisorCoreControlError.unsupported(let message) {
            return .error(400, message)
        } catch SupervisorJobError.busy {
            return .error(409, "Another operation is running")
        } catch SupervisorJobError.recoveryRequired {
            return .error(409, "An interrupted operation requires attention")
        } catch {
            report("Core update failed.")
            return .error(500, "Unable to update Home Assistant")
        }
    }

    private func handleStats(_ request: SupervisorHTTPRequest, version: SupervisorAPIVersion) async
        -> SupervisorHTTPResponse
    {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.range == nil, request.upload == nil, request.body.isEmpty || emptyObject else {
            return .error(400, "Invalid Core stats request")
        }
        do {
            let current = try await stats()
            return Self.ok(current.json(version: version))
        } catch {
            UnifiedLogging.supervisor.error("unable to read Core stats")
            return .error(500, "Unable to read Core stats")
        }
    }

    private func handleSockets(_ request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.range == nil, request.upload == nil, request.body.isEmpty || emptyObject else {
            return .error(400, "Invalid Core sockets request")
        }
        do {
            let current = try await sockets()
            return Self.ok(["sockets": current.map(\.json)])
        } catch {
            UnifiedLogging.supervisor.error("unable to read Core sockets")
            return .error(500, "Unable to read Core sockets")
        }
    }

    private func isOfflineDatabaseMigrationInProgress(_ checkState: SupervisorHTTPTransport.Handler) async -> Bool {
        let result = await checkState(
            SupervisorHTTPRequest(
                method: "GET", target: "/api/core/state",
                range: nil, body: Data()))
        guard result.status == 200, case .data(let data) = result.body,
            let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let recorder = state["recorder_state"] as? [String: Any],
            let migrating = recorder["migration_in_progress"] as? NSNumber,
            CFGetTypeID(migrating) == CFBooleanGetTypeID(),
            migrating.boolValue
        else {
            return false
        }
        let isLive =
            (recorder["migration_is_live"] as? NSNumber)
            .map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
        return !isLive
    }

    private static func strictBool(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return number.boolValue
    }

    private static func ok(_ data: [String: Any]) -> SupervisorHTTPResponse {
        guard
            let body = try? JSONSerialization.data(
                withJSONObject: ["result": "ok", "data": data],
                options: [.sortedKeys])
        else {
            return .error(500, "Unable to encode Core response")
        }
        return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
    }
}
