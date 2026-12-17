import Foundation

struct SupervisorBackupCreateEndpoint: Sendable {
    let start: @Sendable (SupervisorBackupRequest) async throws -> SupervisorJob

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.target == "/backups/new/partial", request.range == nil, request.upload == nil else {
            return .error(400, "Invalid backup request")
        }
        let options: SupervisorBackupRequest
        do {
            options = try JSONDecoder().decode(SupervisorBackupRequest.self, from: request.body)
        } catch SupervisorBackupRequestError.unsupported {
            return .error(400, "Unsupported backup scope or options")
        } catch {
            return .error(400, "Invalid backup options")
        }
        do {
            let job = try await start(options)
            guard job.kind == .backup, job.state == .running else {
                NSLog("macha: invalid Supervisor backup job returned")
                return .error(500, "Unable to start backup")
            }
            let body = try JSONSerialization.data(withJSONObject: [
                "result": "ok",
                "data": ["job_id": job.id.uuidString.lowercased(), "slug": NSNull()]
            ])
            return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
        } catch SupervisorJobError.busy {
            return .error(409, "Another backup or restore is running")
        } catch SupervisorJobError.recoveryRequired {
            return .error(409, "An interrupted operation requires attention")
        } catch {
            NSLog("macha: unable to start Supervisor backup")
            return .error(500, "Unable to start backup")
        }
    }
}
