import Foundation

struct SupervisorJobEndpoint: Sendable {
    let jobs: SupervisorJobs

    func info(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        guard request.target == "/jobs/info", request.body.isEmpty,
            request.range == nil, request.upload == nil
        else {
            return .error(400, "Invalid jobs request")
        }
        do {
            let current = try await jobs.currentReported()
            let ignoreConditions = try await jobs.currentIgnoreConditions()
            return SupervisorHTTPResponse(
                status: 200, contentType: "application/json",
                body: try Self.encode(
                    JobsResponse(
                        data: JobsInfo(
                            ignoreConditions: ignoreConditions,
                            jobs: current.map(Representation.init)
                        )))
            )
        } catch {
            UnifiedLogging.supervisor.error("unable to read Supervisor jobs")
            return .error(500, "Unable to read jobs")
        }
    }

    func options(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard request.target == "/jobs/options", request.range == nil, request.upload == nil,
            let value = try? JSONSerialization.jsonObject(with: request.body),
            let object = value as? [String: Any],
            object.keys.allSatisfy({ $0 == "ignore_conditions" })
        else {
            return .error(400, "Unsupported job options")
        }
        if let rawConditions = object["ignore_conditions"] {
            guard let conditions = rawConditions as? [String] else {
                return .error(400, "Invalid ignore_conditions")
            }
            do {
                try await jobs.setIgnoreConditions(conditions)
            } catch SupervisorJobError.invalidCondition {
                return .error(400, "Unsupported job condition")
            } catch {
                UnifiedLogging.supervisor.error("unable to persist Supervisor job options")
                return .error(500, "Unable to update job options")
            }
        }
        return SupervisorHTTPResponse(
            status: 200, contentType: "application/json",
            body: Data(#"{"result":"ok","data":{}}"#.utf8))
    }

    func reset(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
        guard request.target == "/jobs/reset", request.range == nil, request.upload == nil,
            request.body.isEmpty || emptyObject
        else {
            return .error(400, "Invalid jobs reset request")
        }
        do {
            try await jobs.resetOptions()
            return SupervisorHTTPResponse(
                status: 200, contentType: "application/json",
                body: Data(#"{"result":"ok","data":{}}"#.utf8))
        } catch {
            UnifiedLogging.supervisor.error("unable to reset Supervisor job options")
            return .error(500, "Unable to reset job options")
        }
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "GET" || request.method == "DELETE" else {
            return .error(405, "Method not allowed")
        }
        guard request.target.hasPrefix("/jobs/"),
            let id = Self.identifier(String(request.target.dropFirst("/jobs/".count)))
        else {
            return .error(404, "Job not found")
        }
        if request.method == "DELETE" {
            let emptyObject = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?.isEmpty == true
            guard request.range == nil, request.upload == nil,
                request.body.isEmpty || emptyObject
            else {
                return .error(400, "Invalid job delete request")
            }
            do {
                guard try await jobs.remove(id) else {
                    return .error(404, "Job not found")
                }
                return SupervisorHTTPResponse(
                    status: 200, contentType: "application/json",
                    body: Data(#"{"result":"ok","data":{}}"#.utf8))
            } catch SupervisorJobError.jobRunning {
                return .error(400, "Cannot remove a running job")
            } catch {
                UnifiedLogging.supervisor.error("unable to remove Supervisor job")
                return .error(500, "Unable to remove job")
            }
        }
        do {
            guard let job = try await jobs.reported(id) else {
                return .error(404, "Job not found")
            }
            return SupervisorHTTPResponse(
                status: 200, contentType: "application/json",
                body: try Self.encode(Response(result: "ok", data: Representation(job))))
        } catch {
            UnifiedLogging.supervisor.error("unable to read Supervisor job")
            return .error(500, "Unable to read job")
        }
    }

    static func event(for job: SupervisorJob) throws -> Data {
        try encode(EventRequest(operation: "event", data: Event(event: "job", data: Representation(job))))
    }

    private static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    private static func identifier(_ value: String) -> UUID? {
        let bytes = Array(value.utf8)
        guard bytes.count == 32,
            bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else {
            return nil
        }
        let formatted =
            String(decoding: bytes[0..<8], as: UTF8.self) + "-"
            + String(decoding: bytes[8..<12], as: UTF8.self) + "-"
            + String(decoding: bytes[12..<16], as: UTF8.self) + "-"
            + String(decoding: bytes[16..<20], as: UTF8.self) + "-"
            + String(decoding: bytes[20..<32], as: UTF8.self)
        return UUID(uuidString: formatted)
    }

    private struct Response: Encodable {
        let result: String
        let data: Representation
    }

    private struct JobsResponse: Encodable {
        let result = "ok"
        let data: JobsInfo
    }

    private struct JobsInfo: Encodable {
        let ignoreConditions: [String]
        let jobs: [Representation]

        enum CodingKeys: String, CodingKey {
            case ignoreConditions = "ignore_conditions"
            case jobs
        }
    }

    private struct EventRequest: Encodable {
        let operation: String
        let data: Event
    }

    private struct Event: Encodable {
        let event: String
        let data: Representation
    }

    private struct Representation: Encodable {
        struct JobError: Encodable {
            let type: String
            let message: String
            let stage: String?

            enum CodingKeys: String, CodingKey { case type, message, stage }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(type, forKey: .type)
                try container.encode(message, forKey: .message)
                try container.encode(stage, forKey: .stage)
            }
        }

        let name: String
        let reference: String?
        let uuid: String
        let progress: Int
        let stage: String?
        let done: Bool
        let errors: [JobError]
        let created: Date
        let childJobs: [Representation]
        let extra: String?

        enum CodingKeys: String, CodingKey {
            case name, reference, uuid, progress, stage, done, errors, created, extra
            case childJobs = "child_jobs"
        }

        init(_ job: SupervisorJob) {
            switch job.kind {
            case .backup: name = "backup_manager_partial_backup"
            case .restore: name = "backup_manager_partial_restore"
            case .coreUpdate: name = "core_update"
            case .appInstall: name = "app_manager_install"
            case .appUpdate: name = "app_manager_update"
            case .appRebuild: name = "app_manager_rebuild"
            case .appRemove: name = "app_manager_uninstall"
            case .appStart: name = "app_start"
            case .appStop: name = "app_stop"
            case .appRestart: name = "app_restart"
            case .appOptions: name = "app_options"
            case .importBackup, .deleteBackup: name = "backup_operation"
            }
            reference = job.reference
            uuid = job.hexID
            progress = job.state == .running ? min(max(job.progress ?? 0, 0), 100) : 100
            stage = job.state == .running ? job.stage : nil
            done = job.state != .running
            errors = job.error.map { [JobError(type: "error", message: $0, stage: nil)] } ?? []
            created = job.created
            childJobs = []
            extra = nil
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(reference, forKey: .reference)
            try container.encode(uuid, forKey: .uuid)
            try container.encode(progress, forKey: .progress)
            try container.encode(stage, forKey: .stage)
            try container.encode(done, forKey: .done)
            try container.encode(errors, forKey: .errors)
            try container.encode(created, forKey: .created)
            try container.encode(childJobs, forKey: .childJobs)
            try container.encode(extra, forKey: .extra)
        }
    }
}
