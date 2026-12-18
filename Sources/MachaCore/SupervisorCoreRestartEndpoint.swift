import Foundation

struct SupervisorCoreRestartEndpoint: Sendable {
    let restart: @Sendable () async throws -> Void
    let report: @Sendable (String) -> Void

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.target == "/core/restart", request.range == nil, request.upload == nil,
              request.body.isEmpty || emptyObject else {
            return .error(400, "Invalid Core restart request")
        }
        report("Core restart requested.")
        do {
            try await restart()
            report("Core restart completed.")
            return SupervisorHTTPResponse(status: 200, contentType: "application/json",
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
}
