import Foundation

struct SupervisorBackupDeleteEndpoint: Sendable {
    let remove: @Sendable (String, Set<SupervisorBackupLocation>?) async throws -> Void

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "DELETE" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.upload == nil,
              let url = URLComponents(string: request.target), url.query == nil,
              url.scheme == nil, url.host == nil, url.percentEncodedPath == url.path else {
            return .error(400, "Invalid delete request")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].isEmpty, parts[1] == "backups" else {
            return .error(404, "Backup not found")
        }
        let slug = String(parts[2])
        guard slug.utf8.count == 8,
              slug.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return .error(404, "Backup not found")
        }
        let locations: Set<SupervisorBackupLocation>?
        do {
            let options = request.body.isEmpty ? Options(location: nil)
                : try JSONDecoder().decode(Options.self, from: request.body)
            if let values = options.location {
                guard !values.isEmpty, Set(values).count == values.count else {
                    return .error(400, "Invalid backup locations")
                }
                locations = Set(values)
            } else {
                locations = nil
            }
        } catch {
            return .error(400, "Invalid delete options")
        }
        do {
            try await remove(slug, locations)
            let body = try JSONSerialization.data(withJSONObject: ["result": "ok", "data": [:]])
            return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
        } catch SupervisorJobError.busy {
            return .error(409, "Another backup or restore is running")
        } catch SupervisorJobError.recoveryRequired {
            return .error(409, "An interrupted operation requires attention")
        } catch let error as POSIXError where error.code == .ENOENT {
            return .error(404, "Backup not found")
        } catch {
            NSLog("macha: unable to delete Supervisor backup")
            return .error(500, "Unable to delete backup")
        }
    }

    private struct Options: Decodable {
        let location: [SupervisorBackupLocation]?

        private enum CodingKeys: String, CodingKey { case location }
        private struct Key: CodingKey {
            let stringValue: String
            let intValue: Int?
            init?(stringValue: String) { self.stringValue = stringValue; intValue = nil }
            init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
        }

        init(location: [SupervisorBackupLocation]?) { self.location = location }

        init(from decoder: any Decoder) throws {
            let keys = try decoder.container(keyedBy: Key.self)
            guard keys.allKeys.allSatisfy({ CodingKeys(rawValue: $0.stringValue) != nil }) else {
                throw SupervisorBackupRequestError.unsupported
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            location = try container.decodeIfPresent([SupervisorBackupLocation].self, forKey: .location)
        }
    }
}
