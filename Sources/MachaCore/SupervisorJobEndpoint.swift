import Foundation

struct SupervisorJobEndpoint: Sendable {
    let jobs: SupervisorJobs

    func info(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        guard request.target == "/jobs/info", request.body.isEmpty,
              request.range == nil, request.upload == nil else {
            return .error(400, "Invalid jobs request")
        }
        do {
            let current = try await jobs.currentReported()
            return SupervisorHTTPResponse(
                status: 200, contentType: "application/json",
                body: try Self.encode(JobsResponse(data: JobsInfo(jobs: current.map(Representation.init))))
            )
        } catch {
            NSLog("macha: unable to read Supervisor jobs")
            return .error(500, "Unable to read jobs")
        }
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        guard request.target.hasPrefix("/jobs/"),
              let id = Self.identifier(String(request.target.dropFirst("/jobs/".count))) else {
            return .error(404, "Job not found")
        }
        do {
            guard let job = try await jobs.reported(id),
                  job.kind == .backup || job.kind == .restore || job.kind.isApp else {
                return .error(404, "Job not found")
            }
            return SupervisorHTTPResponse(status: 200, contentType: "application/json",
                                          body: try Self.encode(Response(result: "ok", data: Representation(job))))
        } catch {
            NSLog("macha: unable to read Supervisor job")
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
              bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        let formatted = String(decoding: bytes[0..<8], as: UTF8.self) + "-"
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
        let ignore_conditions: [String] = []
        let jobs: [Representation]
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
            case .appInstall: name = "app_manager_install"
            case .appUpdate: name = "app_manager_update"
            case .appRemove: name = "app_manager_uninstall"
            case .appStart: name = "app_start"
            case .appStop: name = "app_stop"
            case .appRestart: name = "app_restart"
            case .appOptions: name = "app_options"
            case .importBackup, .deleteBackup: name = "backup_operation"
            }
            reference = job.reference
            uuid = job.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            progress = job.state == .running ? 0 : 100
            stage = nil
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
