import Foundation

struct SupervisorBackupRestoreEndpoint: Sendable {
    let start: @Sendable (String, SupervisorRestoreRequest) async throws -> SupervisorJob

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) async
        -> SupervisorHTTPResponse
    {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil,
            let url = URLComponents(string: request.target), url.query == nil,
            url.scheme == nil, url.host == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid restore request")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0].isEmpty, parts[1] == "backups",
            parts[3] == "restore", parts[4] == "partial" || parts[4] == "full"
        else {
            return .error(404, "Backup not found")
        }
        let restoreType: SupervisorBackupType = parts[4] == "full" ? .full : .partial
        let slug = String(parts[2])
        guard slug.utf8.count == 8,
            slug.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else {
            return .error(404, "Backup not found")
        }
        let options: SupervisorRestoreRequest
        do {
            let decoder = JSONDecoder()
            decoder.userInfo[.supervisorAPIVersion] = version
            decoder.userInfo[.supervisorBackupType] = restoreType
            let body = (restoreType == .full && request.body.isEmpty) ? Data("{}".utf8) : request.body
            options = try decoder.decode(SupervisorRestoreRequest.self, from: body)
        } catch SupervisorBackupRequestError.unsupported {
            return .error(400, "Unsupported restore scope or options")
        } catch {
            return .error(400, "Invalid restore options")
        }
        do {
            let job = try await start(slug, options)
            guard job.kind == .restore else {
                UnifiedLogging.supervisor.error("invalid Supervisor restore job returned")
                return .error(500, "Unable to start restore")
            }
            if options.background {
                guard job.state == .running else {
                    UnifiedLogging.supervisor.error("invalid Supervisor restore job returned")
                    return .error(500, "Unable to start restore")
                }
                let body = try JSONSerialization.data(withJSONObject: [
                    "result": "ok", "data": ["job_id": job.hexID],
                ])
                return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
            }
            switch job.state {
            case .succeeded:
                let body = try JSONSerialization.data(withJSONObject: [
                    "result": "ok", "data": ["job_id": job.hexID],
                ])
                return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
            case .failed:
                return .error(500, job.error ?? "Restore failed")
            case .running:
                UnifiedLogging.supervisor.error("synchronous Supervisor restore job did not complete")
                return .error(500, "Unable to complete restore")
            }
        } catch SupervisorJobError.busy {
            return .error(409, "Another backup or restore is running")
        } catch SupervisorJobError.recoveryRequired {
            return .error(409, "An interrupted operation requires attention")
        } catch let error as POSIXError where error.code == .ENOENT {
            return .error(404, "Backup not found")
        } catch {
            UnifiedLogging.supervisor.error("unable to start Supervisor restore")
            return .error(500, "Unable to start restore")
        }
    }
}
