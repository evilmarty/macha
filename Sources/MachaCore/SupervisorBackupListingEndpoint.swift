import Foundation

struct SupervisorBackupListingEndpoint: Sendable {
    let storage: SupervisorBackupStorage

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) async
        -> SupervisorHTTPResponse
    {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        guard request.range == nil, request.body.isEmpty, request.upload == nil,
            let url = URLComponents(string: request.target), url.query == nil,
            url.scheme == nil, url.host == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid backup request")
        }
        let slug: String?
        let isInfoList: Bool
        if url.path == "/backups" {
            slug = nil
            isInfoList = false
        } else if url.path == "/backups/info" {
            slug = nil
            isInfoList = true
        } else {
            let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0].isEmpty, parts[1] == "backups", parts[3] == "info" else {
                return .error(404, "Backup not found")
            }
            slug = String(parts[2])
            isInfoList = false
            guard slug?.utf8.count == 8,
                slug?.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) == true
            else {
                return .error(404, "Backup not found")
            }
        }
        do {
            let entries = try await storage.metadataSnapshot(slug: slug)
            let representations = try Self.representations(entries, version: version)
            if let slug {
                guard let backup = representations[slug] else { return .error(404, "Backup not found") }
                return try Self.json(["result": "ok", "data": backup.details])
            }
            let summaries = representations.keys.sorted().compactMap { key -> [String: Any]? in
                guard let backup = representations[key], backup.primaryLocation != .cloud else { return nil }
                return backup.summary
            }
            var data: [String: Any] = ["backups": summaries]
            if isInfoList {
                data["days_until_stale"] = await storage.daysUntilStale()
            }
            return try Self.json(["result": "ok", "data": data])
        } catch {
            UnifiedLogging.supervisor.error("unable to read Supervisor backup metadata")
            return .error(500, "Unable to read backup metadata")
        }
    }

    private struct Representation {
        let primaryLocation: SupervisorBackupLocation
        let details: [String: Any]
        let summary: [String: Any]
    }

    private struct Builder {
        var primaryLocation: SupervisorBackupLocation
        var primarySize: Int64
        var primaryProtected: Bool
        var locations: Set<SupervisorBackupLocation>
        var locationAttributes: [String: Any]
        let metadata: SupervisorBackupMetadata
        let document: Data
        let rawDocument: [String: Any]

        func build(version: SupervisorAPIVersion) -> Representation {
            let appsKey = version == .v2 ? "apps" : "addons"
            let mountLocations =
                locations
                .compactMap { location -> String? in
                    if case .mount(let name) = location { return name }
                    return nil
                }
                .sorted()
                .map { SupervisorBackupLocation.mount($0) }
            let orderedLocations: [Any] = ([SupervisorBackupLocation.local] + mountLocations + [.cloud])
                .filter { locations.contains($0) }
                .map { Self.apiLocation($0) }
            let sizeMB = (Double(primarySize) / 1_048_576 * 100).rounded() / 100
            let common: [String: Any] = [
                "slug": metadata.slug,
                "name": metadata.name,
                "date": metadata.date,
                "type": metadata.type,
                "compressed": metadata.compressed,
                "protected": primaryProtected,
                "size": sizeMB,
                "size_bytes": primarySize,
                "location": Self.apiLocation(primaryLocation),
                "locations": orderedLocations,
                "location_attributes": locationAttributes,
            ]
            var details = common
            details["supervisor_version"] = "macha"
            details["homeassistant"] = metadata.homeassistant.map { $0.version as Any } ?? NSNull()
            details[appsKey] = metadata.addons.map { addon -> [String: Any] in
                var entry: [String: Any] = [
                    "slug": addon.slug,
                    "name": addon.name,
                    "version": addon.version,
                ]
                if let size = addon.size {
                    entry["size"] = size
                }
                return entry
            }
            details["repositories"] = metadata.repositories
            details["folders"] = metadata.folders
            details["homeassistant_exclude_database"] =
                metadata.homeassistant.map { $0.excludeDatabase as Any } ?? NSNull()
            details["extra"] = rawDocument["extra"] ?? NSNull()
            var summary = common
            summary["content"] = [
                "homeassistant": metadata.homeassistant != nil,
                appsKey: metadata.addons.map(\.slug),
                "folders": metadata.folders,
            ]
            return Representation(primaryLocation: primaryLocation, details: details, summary: summary)
        }

        private static func apiLocation(_ location: SupervisorBackupLocation) -> Any {
            switch location {
            case .local: NSNull()
            case .cloud: location.rawValue
            case .mount(let name): name
            }
        }
    }

    private static func representations(
        _ entries: [SupervisorBackupStorage.MetadataEntry],
        version: SupervisorAPIVersion
    ) throws -> [String: Representation] {
        var builders: [String: Builder] = [:]
        for entry in entries {
            let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: entry.document)
            guard let rawDocument = try JSONSerialization.jsonObject(with: entry.document) as? [String: Any] else {
                throw SupervisorBackupStorageError.invalidManifest
            }
            let attributes: [String: Any] = ["protected": metadata.protected, "size_bytes": entry.size]
            if var existing = builders[metadata.slug] {
                guard try SupervisorBackupMetadata.compatible(existing.document, entry.document) else {
                    throw SupervisorBackupStorageError.invalidManifest
                }
                existing.locations.insert(entry.location)
                existing.locationAttributes[entry.location.rawValue] = attributes
                if entry.location == .local {
                    existing.primaryLocation = .local
                    existing.primarySize = entry.size
                    existing.primaryProtected = metadata.protected
                }
                builders[metadata.slug] = existing
                continue
            }
            builders[metadata.slug] = Builder(
                primaryLocation: entry.location,
                primarySize: entry.size,
                primaryProtected: metadata.protected,
                locations: [entry.location],
                locationAttributes: [entry.location.rawValue: attributes],
                metadata: metadata,
                document: entry.document,
                rawDocument: rawDocument
            )
        }
        return builders.mapValues { $0.build(version: version) }
    }

    private static func json(_ object: [String: Any]) throws -> SupervisorHTTPResponse {
        SupervisorHTTPResponse(
            status: 200, contentType: "application/json",
            body: try JSONSerialization.data(withJSONObject: object))
    }
}
