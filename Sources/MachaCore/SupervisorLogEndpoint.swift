import Foundation

struct SupervisorLogEndpoint: Sendable {
    let log: SupervisorLog

    func response(to request: SupervisorHTTPRequest, logPath: String = "/supervisor/logs",
                  defaultLines: Int? = 100) -> SupervisorHTTPResponse {
        guard request.method == "GET" else {
            return .error(405, "Method not allowed")
        }
        guard let url = URLComponents(string: request.target),
              url.scheme == nil, url.host == nil,
              url.percentEncodedPath == url.path else {
            return .error(400, "Invalid request target")
        }
        let follow: Bool
        switch url.path {
        case logPath, "\(logPath)/latest": follow = false
        case "\(logPath)/follow": follow = true
        default: return .error(404, "Not found")
        }
        let items = url.queryItems ?? []
        guard items.allSatisfy({ $0.name == "lines" || $0.name == "no_colors" }),
              items.filter({ $0.name == "lines" }).count <= 1 else {
            return .error(400, "Unsupported log options")
        }
        let linesItem = items.first { $0.name == "lines" }
        let lines = linesItem.map { max(2, Int($0.value ?? "") ?? 100) }
        do {
            let selection = try log.query(range: linesItem == nil ? request.range : nil,
                                          lines: lines ?? (request.range == nil ? defaultLines : nil),
                                          follow: follow)
            var headers = ["x-accel-buffering": "no"]
            if let cursor = selection.cursor { headers["x-first-cursor"] = cursor }
            if let stream = selection.stream {
                return SupervisorHTTPResponse(status: 200, contentType: "text/plain",
                                              stream: stream, headers: headers)
            }
            return SupervisorHTTPResponse(status: 200, contentType: "text/plain",
                                          body: selection.data, headers: headers)
        } catch SupervisorLogError.invalidRange {
            return .error(400, "Invalid log range")
        } catch SupervisorLogError.staleCursor {
            return .error(410, "Log cursor expired")
        } catch {
            NSLog("macha: unable to read Supervisor logs")
            return .error(500, "Unable to read Supervisor logs")
        }
    }
}
