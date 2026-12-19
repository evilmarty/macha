import Foundation

struct SupervisorBackupDownloadEndpoint: Sendable {
    let storage: SupervisorBackupStorage

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        guard let url = URLComponents(string: request.target),
              url.scheme == nil, url.host == nil,
              url.percentEncodedPath == url.path else {
            return .error(400, "Invalid request target")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "backups",
              parts[3] == "download" else {
            return .error(404, "Backup not found")
        }
        let items = url.queryItems ?? []
        guard items.count <= 1,
              items.allSatisfy({ $0.name == "location" && $0.value.flatMap(SupervisorBackupLocation.init(rawValue:)) != nil }),
              request.range == nil, request.body.isEmpty else {
            return .error(400, "Unsupported download options")
        }
        do {
            let slug = String(parts[2])
            let handle: FileHandle
            if let value = items.first?.value, let location = SupervisorBackupLocation(rawValue: value) {
                handle = try await storage.open(slug: slug, location: location)
            } else {
                do {
                    handle = try await storage.open(slug: slug, location: .local)
                } catch let error as POSIXError where error.code == .ENOENT {
                    handle = try await storage.open(slug: slug, location: .cloud)
                }
            }
            let stream = AsyncThrowingStream<Data, any Error>(unfolding: {
                guard let data = try handle.read(upToCount: 64 * 1024), !data.isEmpty else {
                    try handle.close()
                    return nil
                }
                return data
            })
            return SupervisorHTTPResponse(
                status: 200,
                contentType: "application/x-tar",
                stream: stream,
                headers: ["Content-Disposition": "attachment; filename=\"\(slug).tar\""]
            )
        } catch SupervisorBackupStorageError.invalidName {
            return .error(404, "Backup not found")
        } catch let error as POSIXError where error.code == .ENOENT {
            return .error(404, "Backup not found")
        } catch {
            NSLog("macha: unable to open Supervisor backup for download")
            return .error(500, "Unable to download backup")
        }
    }
}
