import Foundation

struct SupervisorPlatformPluginsEndpoint: Sendable {
    static let handledPrefixes = [
        "/os/",
        "/docker/",
        "/dns/",
        "/audio/",
        "/cli/",
        "/multicast/",
        "/observer/",
        "/app/",
    ]

    static func handles(path: String) -> Bool {
        if path == "/os/info" { return false }
        return handledPrefixes.contains { path.hasPrefix($0) }
    }

    func response(to request: SupervisorHTTPRequest, version: SupervisorAPIVersion = .v1) -> SupervisorHTTPResponse {
        guard request.range == nil, request.upload == nil,
            let url = URLComponents(string: request.target),
            url.scheme == nil, url.host == nil, url.query == nil,
            url.fragment == nil, url.percentEncodedPath == url.path
        else {
            return .error(400, "Invalid platform plugin request")
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let namespace = parts.first else { return .error(404, "Not Found") }

        switch namespace {
        case "os":
            return handleOS(parts: parts, request: request)
        case "docker":
            return handleDocker(parts: parts, request: request)
        case "dns":
            return handleDNS(parts: parts, request: request, version: version)
        case "audio":
            return handleAudio(parts: parts, request: request, version: version)
        case "cli":
            return handleCLI(parts: parts, request: request, version: version)
        case "multicast":
            return handleMulticast(parts: parts, request: request, version: version)
        case "observer":
            return handleObserver(parts: parts, request: request, version: version)
        case "app":
            return .error(404, "Supervisor standalone panel is not bundled in macHA")
        default:
            return .error(404, "Not Found")
        }
    }

    private func handleOS(parts: [String], request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        guard parts.count >= 2 else { return .error(404, "Not Found") }
        switch parts[1] {
        case "update":
            guard parts.count == 2 else { return .error(404, "Not Found") }
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(400, "macOS updates must be installed from System Settings -> Software Update on this Mac")
        case "config", "datadisk", "boot-slot", "boards":
            return .error(400, "Home Assistant OS operations are not supported on macOS")
        default:
            return .error(404, "Not Found")
        }
    }

    private func handleDocker(parts: [String], request: SupervisorHTTPRequest) -> SupervisorHTTPResponse {
        switch parts {
        case ["docker", "info"]:
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid docker request") }
            return json([
                "result": "ok",
                "data": [
                    "version": "not installed",
                    "storage": "containerization",
                    "logging": "journald",
                    "registries": [String: Any](),
                ],
            ])
        case ["docker", "registries"]:
            switch request.method {
            case "GET":
                guard validEmptyBody(request.body) else { return .error(400, "Invalid docker request") }
                return json(["result": "ok", "data": [String: Any]()])
            case "POST":
                return .error(400, "Docker registry management is not supported in macHA")
            default:
                return .error(405, "Method not allowed")
            }
        case ["docker", "options"], ["docker", "migrate-storage-driver"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(400, "Docker engine management is not supported in macHA")
        default:
            if parts.count == 3, parts[1] == "registries" {
                guard request.method == "DELETE" else { return .error(405, "Method not allowed") }
                return .error(400, "Docker registry management is not supported in macHA")
            }
            return .error(404, "Not Found")
        }
    }

    private func handleDNS(parts: [String], request: SupervisorHTTPRequest, version: SupervisorAPIVersion)
        -> SupervisorHTTPResponse
    {
        switch parts {
        case ["dns", "info"]:
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid dns request") }
            return json([
                "result": "ok",
                "data": [
                    "version": NSNull(),
                    "version_latest": NSNull(),
                    "update_available": false,
                    "host": NSNull(),
                    "servers": [String](),
                    "locals": [String](),
                    "mdns": true,
                    "llmnr": false,
                    "fallback": false,
                ],
            ])
        case ["dns", "stats"]:
            return pluginStats(request, version: version)
        case ["dns", "update"], ["dns", "restart"], ["dns", "options"], ["dns", "reset"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(400, "Supervisor DNS plugin is not used in macHA")
        default:
            return .error(404, "Not Found")
        }
    }

    private func handleAudio(parts: [String], request: SupervisorHTTPRequest, version: SupervisorAPIVersion)
        -> SupervisorHTTPResponse
    {
        switch parts {
        case ["audio", "info"]:
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid audio request") }
            return json([
                "result": "ok",
                "data": [
                    "version": NSNull(),
                    "version_latest": NSNull(),
                    "update_available": false,
                    "host": NSNull(),
                    "audio": [
                        "card": [[String: Any]](),
                        "application": [[String: Any]](),
                        "input": [[String: Any]](),
                        "output": [[String: Any]](),
                    ],
                ],
            ])
        case ["audio", "stats"]:
            return pluginStats(request, version: version)
        case ["audio", "update"], ["audio", "restart"], ["audio", "reload"], ["audio", "profile"],
            ["audio", "volume", "input"], ["audio", "volume", "output"],
            ["audio", "mute", "input"], ["audio", "mute", "output"],
            ["audio", "default", "input"], ["audio", "default", "output"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(400, "Supervisor Audio plugin is not supported on macOS")
        default:
            return .error(404, "Not Found")
        }
    }

    private func handleCLI(parts: [String], request: SupervisorHTTPRequest, version: SupervisorAPIVersion)
        -> SupervisorHTTPResponse
    {
        switch parts {
        case ["cli", "info"]:
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid cli request") }
            return json([
                "result": "ok",
                "data": [
                    "version": SupervisorCLISocket.bundledVersion,
                    "version_latest": SupervisorCLISocket.bundledVersion,
                    "update_available": false,
                ],
            ])
        case ["cli", "stats"]:
            return pluginStats(request, version: version)
        case ["cli", "update"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(400, "The Home Assistant CLI is bundled with macHA.app and updates with macHA")
        default:
            return .error(404, "Not Found")
        }
    }

    private func handleMulticast(parts: [String], request: SupervisorHTTPRequest, version: SupervisorAPIVersion)
        -> SupervisorHTTPResponse
    {
        switch parts {
        case ["multicast", "info"]:
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid multicast request") }
            return json([
                "result": "ok",
                "data": [
                    "version": NSNull(),
                    "version_latest": NSNull(),
                    "update_available": false,
                ],
            ])
        case ["multicast", "stats"]:
            return pluginStats(request, version: version)
        case ["multicast", "update"], ["multicast", "restart"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(400, "Supervisor Multicast plugin is managed by macHA's built-in mDNS relay")
        default:
            return .error(404, "Not Found")
        }
    }

    private func handleObserver(parts: [String], request: SupervisorHTTPRequest, version: SupervisorAPIVersion)
        -> SupervisorHTTPResponse
    {
        switch parts {
        case ["observer", "info"]:
            guard request.method == "GET" else { return .error(405, "Method not allowed") }
            guard validEmptyBody(request.body) else { return .error(400, "Invalid observer request") }
            return json([
                "result": "ok",
                "data": [
                    "version": NSNull(),
                    "version_latest": NSNull(),
                    "update_available": false,
                    "host": NSNull(),
                ],
            ])
        case ["observer", "stats"]:
            return pluginStats(request, version: version)
        case ["observer", "update"]:
            guard request.method == "POST" else { return .error(405, "Method not allowed") }
            return .error(400, "Supervisor Observer plugin is not used in macHA")
        default:
            return .error(404, "Not Found")
        }
    }

    private func pluginStats(_ request: SupervisorHTTPRequest, version: SupervisorAPIVersion) -> SupervisorHTTPResponse
    {
        guard request.method == "GET" else { return .error(405, "Method not allowed") }
        guard validEmptyBody(request.body) else { return .error(400, "Invalid stats request") }
        var data: [String: Any] = [
            "memory_usage": 0,
            "memory_limit": 0,
            "memory_percent": 0.0,
            "network_rx": 0,
            "network_tx": 0,
            "blk_read": 0,
            "blk_write": 0,
        ]
        if version == .v1 {
            data["cpu_percent"] = 0.0
        } else {
            data["cpu_usage"] = 0
            data["cpu_system_usage"] = 0
            data["online_cpus"] = ProcessInfo.processInfo.processorCount
        }
        return json(["result": "ok", "data": data])
    }

    private func validEmptyBody(_ body: Data) -> Bool {
        if body.isEmpty { return true }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return object.isEmpty
    }

    private func json(_ object: [String: Any]) -> SupervisorHTTPResponse {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return .error(500, "Failed to encode response")
        }
        return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: data)
    }
}
