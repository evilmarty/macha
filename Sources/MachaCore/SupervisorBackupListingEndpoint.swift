import Foundation

struct SupervisorBackupListingEndpoint: Sendable {
    let storage: SupervisorBackupStorage

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.body.isEmpty, request.upload == nil,
              let url = URLComponents(string: request.target), url.query == nil,
              url.scheme == nil, url.host == nil, url.percentEncodedPath == url.path else {
            return .error(400, "Invalid backup request")
        }
        let slug: String?
        if url.path == "/backups" {
            slug = nil
        } else {
            let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0].isEmpty, parts[1] == "backups", parts[3] == "info" else {
                return .error(404, "Backup not found")
            }
            slug = String(parts[2])
            guard slug?.utf8.count == 8,
                  slug?.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) == true else {
                return .error(404, "Backup not found")
            }
        }
        do {
            let entries = try await storage.metadataSnapshot(slug: slug)
            let representations = try Self.representations(entries)
            if let slug {
                guard let backup = representations[slug] else { return .error(404, "Backup not found") }
                return try Self.json(["result": "ok", "data": backup.details])
            }
            return try Self.json(["result": "ok", "data": [
                "backups": representations.keys.sorted().compactMap { representations[$0]?.summary }
            ]])
        } catch {
            NSLog("macha: unable to read Supervisor backup metadata")
            return .error(500, "Unable to read backup metadata")
        }
    }

    private struct Representation {
        var details: [String: Any]
        var summary: [String: Any]
        let document: Data
    }

    private static func representations(_ entries: [SupervisorBackupStorage.MetadataEntry]) throws -> [String: Representation] {
        var result: [String: Representation] = [:]
        for entry in entries {
            let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: entry.document)
            guard let document = try JSONSerialization.jsonObject(with: entry.document) as? [String: Any] else {
                throw SupervisorBackupStorageError.invalidManifest
            }
            let attributes: [String: Any] = ["protected": metadata.protected, "size_bytes": entry.size]
            if var existing = result[metadata.slug] {
                guard try SupervisorBackupMetadata.compatible(existing.document, entry.document) else {
                    throw SupervisorBackupStorageError.invalidManifest
                }
                var locations = existing.details["location_attributes"] as? [String: Any] ?? [:]
                locations[entry.location.rawValue] = attributes
                existing.details["location_attributes"] = locations
                existing.summary["location_attributes"] = locations
                result[metadata.slug] = existing
                continue
            }
            let locations = [entry.location.rawValue: attributes]
            let common: [String: Any] = [
                "slug": metadata.slug, "name": metadata.name, "date": metadata.date,
                "type": metadata.type, "compressed": metadata.compressed,
                "location_attributes": locations
            ]
            var details = common
            details["supervisor_version"] = "macha"
            details["homeassistant"] = metadata.homeassistant.version
            details["addons"] = [[String: Any]]()
            details["repositories"] = [String]()
            details["folders"] = metadata.folders
            details["homeassistant_exclude_database"] = metadata.homeassistant.excludeDatabase as Any? ?? NSNull()
            details["extra"] = document["extra"] ?? NSNull()
            var summary = common
            summary["content"] = ["homeassistant": true, "addons": [String](), "folders": metadata.folders]
            result[metadata.slug] = Representation(details: details, summary: summary, document: entry.document)
        }
        return result
    }

    private static func json(_ object: [String: Any]) throws -> SupervisorHTTPResponse {
        SupervisorHTTPResponse(status: 200, contentType: "application/json",
                               body: try JSONSerialization.data(withJSONObject: object))
    }
}
