import CoreFoundation
import Foundation

struct SupervisorCoreRestartEndpoint: Sendable {
    let checkState: SupervisorHTTPTransport.Handler?
    let restart: @Sendable (Bool) async throws -> Void
    let report: @Sendable (String) -> Void

    init(
        checkState: SupervisorHTTPTransport.Handler? = nil,
        restart: @escaping @Sendable (Bool) async throws -> Void,
        report: @escaping @Sendable (String) -> Void
    ) {
        self.checkState = checkState
        self.restart = restart
        self.report = report
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.target == "/core/restart" || request.target == "/homeassistant/restart",
            request.range == nil, request.upload == nil
        else {
            return .error(400, "Invalid Core restart request")
        }
        var safeMode = false
        var force = false
        if !request.body.isEmpty {
            guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                object.keys.allSatisfy({ ["safe_mode", "force"].contains($0) })
            else {
                return .error(400, "Invalid Core restart request")
            }
            if let value = object["safe_mode"] {
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    return .error(400, "Invalid Core restart request")
                }
                safeMode = number.boolValue
            }
            if let value = object["force"] {
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    return .error(400, "Invalid Core restart request")
                }
                force = number.boolValue
            }
        }
        if !force, let checkState, await isOfflineDatabaseMigrationInProgress(checkState) {
            report("Core restart rejected: offline database migration in progress.")
            return .error(400, "Offline database migration in progress, try again after it has completed")
        }
        report(safeMode ? "Core safe mode restart requested." : "Core restart requested.")
        do {
            try await restart(safeMode)
            report("Core restart completed.")
            return SupervisorHTTPResponse(
                status: 200, contentType: "application/json",
                body: Data(#"{"result":"ok","data":{}}"#.utf8))
        } catch SupervisorJobError.busy {
            report("Core restart rejected: another operation is running.")
            return .error(409, "Another operation is running")
        } catch SupervisorJobError.recoveryRequired {
            report("Core restart rejected: recovery is required.")
            return .error(409, "An interrupted operation requires attention")
        } catch {
            report("Core restart failed.")
            return .error(500, "Unable to restart Home Assistant")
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
}
