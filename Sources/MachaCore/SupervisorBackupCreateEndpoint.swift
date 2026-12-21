import Foundation

struct SupervisorBackupCreateEndpoint: Sendable {
    let start: @Sendable (SupervisorBackupRequest) async throws -> SupervisorJob

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) async
        -> SupervisorHTTPResponse
    {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        let backupType: SupervisorBackupType
        switch request.target {
        case "/backups/new/partial":
            backupType = .partial
        case "/backups/new/full":
            backupType = .full
        default:
            return .error(400, "Invalid backup request")
        }
        guard request.range == nil, request.upload == nil else {
            return .error(400, "Invalid backup request")
        }
        let options: SupervisorBackupRequest
        do {
            let decoder = JSONDecoder()
            decoder.userInfo[.supervisorAPIVersion] = version
            decoder.userInfo[.supervisorBackupType] = backupType
            let body = (backupType == .full && request.body.isEmpty) ? Data("{}".utf8) : request.body
            options = try decoder.decode(SupervisorBackupRequest.self, from: body)
        } catch SupervisorBackupRequestError.unsupported {
            UnifiedLogging.supervisor.warning(
                "rejected Supervisor backup request (\(request.target, privacy: .public)): unsupported scope or options"
            )
            return .error(400, "Unsupported backup scope or options")
        } catch {
            UnifiedLogging.supervisor.warning(
                "rejected Supervisor backup request (\(request.target, privacy: .public)): invalid options (\(Self.decodeErrorSummary(error), privacy: .public))"
            )
            return .error(400, "Invalid backup options")
        }
        do {
            let job = try await start(options)
            guard job.kind == .backup else {
                UnifiedLogging.supervisor.error("invalid Supervisor backup job returned")
                return .error(500, "Unable to start backup")
            }
            if options.background {
                guard job.state == .running else {
                    UnifiedLogging.supervisor.error("invalid Supervisor backup job returned")
                    return .error(500, "Unable to start backup")
                }
                let body = try JSONSerialization.data(withJSONObject: [
                    "result": "ok",
                    "data": ["job_id": job.hexID],
                ])
                return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
            }
            switch job.state {
            case .succeeded:
                guard let slug = job.reference else {
                    UnifiedLogging.supervisor.error("completed Supervisor backup job missing slug")
                    return .error(500, "Unable to complete backup")
                }
                let body = try JSONSerialization.data(withJSONObject: [
                    "result": "ok",
                    "data": ["job_id": job.hexID, "slug": slug],
                ])
                return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
            case .failed:
                return .error(500, job.error ?? "Backup creation failed")
            case .running:
                UnifiedLogging.supervisor.error("synchronous Supervisor backup job did not complete")
                return .error(500, "Unable to complete backup")
            }
        } catch SupervisorJobError.busy {
            return .error(409, "Another backup or restore is running")
        } catch SupervisorJobError.recoveryRequired {
            return .error(409, "An interrupted operation requires attention")
        } catch {
            UnifiedLogging.supervisor.error("unable to start Supervisor backup")
            return .error(500, "Unable to start backup")
        }
    }

    private static func decodeErrorSummary(_ error: any Error) -> String {
        switch error {
        case DecodingError.typeMismatch(_, let context):
            return "typeMismatch at \(codingPath(context))"
        case DecodingError.valueNotFound(_, let context):
            return "valueNotFound at \(codingPath(context))"
        case DecodingError.keyNotFound(let key, let context):
            return "keyNotFound \(key.stringValue) at \(codingPath(context))"
        case DecodingError.dataCorrupted(let context):
            return "dataCorrupted at \(codingPath(context))"
        default:
            return String(describing: type(of: error))
        }
    }

    private static func codingPath(_ context: DecodingError.Context) -> String {
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? "<root>" : path
    }
}
