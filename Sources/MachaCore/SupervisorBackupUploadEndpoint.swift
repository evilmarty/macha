import Foundation

struct SupervisorBackupUploadEndpoint: Sendable {
    let importBackup: @Sendable (SupervisorUploadFile, SupervisorBackupLocation, String?) async throws -> String

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "POST" else { return .error(405, "Method not allowed") }
        guard let upload = request.upload, request.body.isEmpty, request.range == nil,
              let url = URLComponents(string: request.target), url.path == "/backups/new/upload",
              url.scheme == nil, url.host == nil, url.percentEncodedPath == url.path else {
            return .error(400, "Invalid upload request")
        }
        let items = url.queryItems ?? []
        let locations = items.filter { $0.name == "location" }
        let filenames = items.filter { $0.name == "filename" }
        guard items.count == locations.count + filenames.count,
              locations.count <= 1, filenames.count <= 1 else {
            return .error(400, "Unsupported upload options")
        }
        let location: SupervisorBackupLocation
        if let item = locations.first {
            guard let value = item.value, let decoded = SupervisorBackupLocation(rawValue: value) else {
                return .error(400, "Unsupported upload location")
            }
            location = decoded
        } else {
            location = .local
        }
        let filename = filenames.first?.value
        if !filenames.isEmpty {
            guard let filename, !filename.isEmpty, filename != ".", filename != "..",
                  filename.utf8.count <= 255, !filename.contains("/"), !filename.contains("\0") else {
                return .error(400, "Invalid backup filename")
            }
        }
        do {
            let slug = try await importBackup(upload, location, filename)
            guard slug.utf8.count == 8,
                  slug.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                NSLog("macha: invalid imported Supervisor backup identifier")
                return .error(500, "Unable to import backup")
            }
            let body = try JSONSerialization.data(withJSONObject: [
                "result": "ok", "data": ["slug": slug]
            ])
            return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: body)
        } catch SupervisorJobError.busy {
            return .error(409, "Another backup or restore is running")
        } catch SupervisorJobError.recoveryRequired {
            return .error(409, "An interrupted operation requires attention")
        } catch SupervisorBackupStorageError.invalidArchive {
            return .error(400, "Invalid backup archive")
        } catch {
            NSLog("macha: unable to import Supervisor backup")
            return .error(500, "Unable to import backup")
        }
    }
}
