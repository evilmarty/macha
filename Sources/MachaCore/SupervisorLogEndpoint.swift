import Foundation

struct SupervisorLogEndpoint: Sendable {
    let log: any SupervisorLogSource
    let bootID: @Sendable () -> String

    init(log: any SupervisorLogSource, bootID: @escaping @Sendable () -> String = SupervisorHostEndpoint.currentBootID)
    {
        self.log = log
        self.bootID = bootID
    }

    func response(
        to request: SupervisorHTTPRequest, logPath: String = "/supervisor/logs",
        defaultLines: Int? = 100
    ) -> SupervisorHTTPResponse {
        guard request.method == "GET" else {
            return .error(405, "Method not allowed")
        }
        guard let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil,
            url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid request target")
        }
        let follow: Bool
        switch url.path {
        case logPath, "\(logPath)/latest":
            follow = false
        case "\(logPath)/follow":
            follow = true
        case let path where path.hasPrefix("\(logPath)/boots/"):
            let suffix = path.dropFirst("\(logPath)/boots/".count)
            let parts = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty, !parts[0].isEmpty else { return .error(404, "Not found") }
            if parts.count == 1 {
                follow = false
            } else if parts.count == 2 && parts[1] == "latest" {
                follow = false
            } else if parts.count == 2 && parts[1] == "follow" {
                follow = true
            } else {
                return .error(404, "Not found")
            }
            let boot = parts[0]
            guard boot == "0" || boot == bootID() else {
                return .error(400, "Boot ID not found")
            }
        default:
            return .error(404, "Not found")
        }
        guard let contentType = Self.negotiateContentType(request.accept) else {
            return .error(406, "Not Acceptable")
        }
        let items = url.queryItems ?? []
        guard items.allSatisfy({ $0.name == "lines" || $0.name == "no_colors" }),
            items.filter({ $0.name == "lines" }).count <= 1,
            items.filter({ $0.name == "no_colors" }).count <= 1
        else {
            return .error(400, "Unsupported log options")
        }
        let stripColors: Bool
        if let noColorsItem = items.first(where: { $0.name == "no_colors" }) {
            guard let parsed = Self.parseBoolQueryValue(noColorsItem.value) else {
                return .error(400, "Invalid no_colors value")
            }
            stripColors = parsed
        } else {
            stripColors = false
        }
        let linesItem = items.first { $0.name == "lines" }
        let lines = linesItem.map { max(2, Int($0.value ?? "") ?? 100) }
        do {
            let selection = try log.query(
                range: linesItem == nil ? request.range : nil,
                lines: lines ?? (request.range == nil ? defaultLines : nil),
                follow: follow)
            var headers = ["x-accel-buffering": "no"]
            if let cursor = selection.cursor { headers["x-first-cursor"] = cursor }
            if let stream = selection.stream {
                let outputStream = stripColors ? Self.stripANSI(stream: stream) : stream
                return SupervisorHTTPResponse(
                    status: 200, contentType: contentType,
                    stream: outputStream, headers: headers)
            }
            let body = stripColors ? Self.stripANSI(selection.data) : selection.data
            return SupervisorHTTPResponse(
                status: 200, contentType: contentType,
                body: body, headers: headers)
        } catch SupervisorLogError.invalidRange {
            return .error(400, "Invalid log range")
        } catch SupervisorLogError.staleCursor {
            return .error(410, "Log cursor expired")
        } catch {
            UnifiedLogging.supervisor.error(
                "unable to read logs for \(logPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .error(500, "Unable to read logs")
        }
    }

    static func negotiateContentType(_ acceptHeader: String?) -> String? {
        guard let acceptHeader else { return "text/plain" }
        let trimmed = acceptHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "text/plain" }

        struct MediaRange {
            let type: String
            let subtype: String
            let quality: Double
            let index: Int
        }

        var ranges: [MediaRange] = []
        for (index, rawPart) in trimmed.split(separator: ",").enumerated() {
            let segments = rawPart.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = segments.first, !first.isEmpty else { continue }
            let typeParts = first.lowercased().split(separator: "/", omittingEmptySubsequences: false)
            guard typeParts.count == 2, !typeParts[0].isEmpty, !typeParts[1].isEmpty else { continue }
            var quality = 1.0
            var validQuality = true
            for param in segments.dropFirst() {
                let kv = param.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2, kv[0].lowercased() == "q" {
                    guard let q = Double(kv[1]), q >= 0.0, q <= 1.0 else {
                        validQuality = false
                        break
                    }
                    quality = q
                }
            }
            guard validQuality else { continue }
            ranges.append(
                MediaRange(
                    type: String(typeParts[0]), subtype: String(typeParts[1]),
                    quality: quality, index: index))
        }
        guard !ranges.isEmpty else { return nil }

        let supported = ["text/plain", "text/x-log"]
        var bestType: String?
        var bestQuality = 0.0
        var bestOrder = Int.max

        for candidate in supported {
            let parts = candidate.split(separator: "/")
            let candType = String(parts[0])
            let candSubtype = String(parts[1])
            var matchedSpecificity = -1
            var matchedQuality = 0.0
            var matchedOrder = Int.max

            for range in ranges {
                let specificity: Int
                if range.type == candType && range.subtype == candSubtype {
                    specificity = 2
                } else if range.type == candType && range.subtype == "*" {
                    specificity = 1
                } else if range.type == "*" && range.subtype == "*" {
                    specificity = 0
                } else {
                    continue
                }
                if specificity > matchedSpecificity
                    || (specificity == matchedSpecificity && range.quality > matchedQuality)
                {
                    matchedSpecificity = specificity
                    matchedQuality = range.quality
                    matchedOrder = range.index
                }
            }
            guard matchedSpecificity >= 0, matchedQuality > 0.0 else { continue }
            if matchedQuality > bestQuality || (matchedQuality == bestQuality && matchedOrder < bestOrder) {
                bestType = candidate
                bestQuality = matchedQuality
                bestOrder = matchedOrder
            }
        }
        return bestType
    }

    private static func parseBoolQueryValue(_ value: String?) -> Bool? {
        guard let value, !value.isEmpty else { return true }
        switch value.lowercased() {
        case "1", "true": return true
        case "0", "false": return false
        default: return nil
        }
    }

    static func stripANSI(_ data: Data) -> Data {
        var stripper = ANSIStripper()
        var output = stripper.process(data)
        output.append(stripper.finish())
        return output
    }

    private static func stripANSI(stream: AsyncThrowingStream<Data, Error>) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var stripper = ANSIStripper()
                do {
                    for try await chunk in stream {
                        let cleaned = stripper.process(chunk)
                        if !cleaned.isEmpty {
                            continuation.yield(cleaned)
                        }
                    }
                    let tail = stripper.finish()
                    if !tail.isEmpty {
                        continuation.yield(tail)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private struct ANSIStripper {
        private enum State {
            case normal
            case escape
            case csiParams
            case csiIntermediate
        }

        private var state: State = .normal
        private var pending: [UInt8] = []

        mutating func process(_ data: Data) -> Data {
            var output = Data()
            output.reserveCapacity(data.count)
            for byte in data {
                switch state {
                case .normal:
                    if byte == 0x1B {
                        state = .escape
                        pending.append(byte)
                    } else {
                        output.append(byte)
                    }
                case .escape:
                    if byte == 0x5B {  // '['
                        state = .csiParams
                        pending.append(byte)
                    } else {
                        output.append(contentsOf: pending)
                        pending.removeAll(keepingCapacity: true)
                        if byte == 0x1B {
                            pending.append(byte)
                        } else {
                            state = .normal
                            output.append(byte)
                        }
                    }
                case .csiParams:
                    if (0x30...0x3F).contains(byte) {
                        pending.append(byte)
                    } else if (0x20...0x2F).contains(byte) {
                        state = .csiIntermediate
                        pending.append(byte)
                    } else if (0x40...0x7E).contains(byte) {
                        pending.removeAll(keepingCapacity: true)
                        state = .normal
                    } else {
                        output.append(contentsOf: pending)
                        pending.removeAll(keepingCapacity: true)
                        if byte == 0x1B {
                            state = .escape
                            pending.append(byte)
                        } else {
                            state = .normal
                            output.append(byte)
                        }
                    }
                case .csiIntermediate:
                    if (0x20...0x2F).contains(byte) {
                        pending.append(byte)
                    } else if (0x40...0x7E).contains(byte) {
                        pending.removeAll(keepingCapacity: true)
                        state = .normal
                    } else {
                        output.append(contentsOf: pending)
                        pending.removeAll(keepingCapacity: true)
                        if byte == 0x1B {
                            state = .escape
                            pending.append(byte)
                        } else {
                            state = .normal
                            output.append(byte)
                        }
                    }
                }
            }
            return output
        }

        mutating func finish() -> Data {
            defer {
                pending.removeAll(keepingCapacity: false)
                state = .normal
            }
            return Data(pending)
        }
    }
}
