import Foundation
import Security

// Each guest gets a separate listener and token. Never expose the Core socket
// or forward an app request directly to the trusted Supervisor router.
actor SupervisorAppGateway {
    private let transport: SupervisorHTTPTransport
    private let socketTransport: SupervisorHTTPTransport?
    private let socketURL: URL?

    private init(transport: SupervisorHTTPTransport,
                 socketTransport: SupervisorHTTPTransport? = nil,
                 socketURL: URL? = nil) {
        self.transport = transport
        self.socketTransport = socketTransport
        self.socketURL = socketURL
    }

    static func makeToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func start(host: String, port: Int, guest: String, token: String,
                      slug: String, supervisorAPI: Bool, supervisorRole: SupervisorAppRole = .default,
                      homeAssistantAPI: Bool = false, authAPI: Bool = false,
                      services: [SupervisorAppServiceAccess] = [],
                      discovery: [String] = [],
                      socketDirectory: URL? = nil,
                      coreSocket: URL? = nil,
                      coreVersion: @escaping @Sendable () async -> String = { MachaRuntime.supervisedCoreVersion },
                      coreHandler: @escaping SupervisorHTTPTransport.Handler = { _ in
                          .error(503, "Home Assistant API is unavailable")
                      },
                      authHandler: SupervisorHTTPTransport.Handler? = nil,
                      servicesHandler: SupervisorHTTPTransport.Handler? = nil,
                      discoveryHandler: SupervisorHTTPTransport.Handler? = nil,
                      selfInfoHandler: SupervisorHTTPTransport.Handler? = nil,
                      selfOptionsHandler: SupervisorHTTPTransport.Handler? = nil,
                      handler: @escaping SupervisorHTTPTransport.Handler) async throws -> SupervisorAppGateway {
        guard SupervisorAppRecord.validSlug(slug) else { throw SupervisorAppRegistryError.invalidRecord }
        let routeHandler: SupervisorHTTPTransport.Handler = { request in
            guard let route = authorizedTarget(request, slug: slug, supervisorAPI: supervisorAPI,
                                               supervisorRole: supervisorRole, homeAssistantAPI: homeAssistantAPI,
                                               authAPI: authAPI, services: services, discovery: discovery) else {
                return .error(403, "App operation is not permitted")
            }
            if request.target == "/addons/self/info" || request.target == "/v2/apps/self/info", let selfInfoHandler {
                guard request.upgrade == nil else { return .error(400, "Invalid app request") }
                return await selfInfoHandler(request)
            }
            if request.target == "/addons/self/options/config" || request.target == "/v2/apps/self/options/config" {
                guard request.upgrade == nil else { return .error(400, "Invalid app request") }
                guard let selfOptionsHandler else { return .error(503, "App configuration is unavailable") }
                return await selfOptionsHandler(request)
            }
            let target: String
            let destination: SupervisorHTTPTransport.Handler
            switch route {
            case .supervisor(let path):
                guard request.upgrade == nil else { return .error(400, "Invalid app request") }
                target = path
                destination = handler
            case .core(let path):
                guard request.upgrade == nil else { return .error(501, "WebSocket proxy is unavailable") }
                target = path
                destination = coreHandler
            case .auth:
                guard request.upgrade == nil else { return .error(400, "Invalid app request") }
                guard let authHandler else { return .error(503, "Auth API is unavailable") }
                return await authHandler(request)
            case .services:
                guard request.upgrade == nil else { return .error(400, "Invalid app request") }
                guard let servicesHandler else { return .error(503, "Services API is unavailable") }
                return await servicesHandler(request)
            case .discovery:
                guard request.upgrade == nil else { return .error(400, "Invalid app request") }
                guard let discoveryHandler else { return .error(503, "Discovery API is unavailable") }
                return await discoveryHandler(request)
            }
            let routed = SupervisorHTTPRequest(method: request.method, target: target, range: request.range,
                                               body: request.body, upload: request.upload,
                                               contentType: request.contentType, accept: request.accept,
                                               forwardHeaders: request.forwardHeaders)
            return await destination(routed)
        }
        let webSocketConfig = homeAssistantAPI ? coreSocket.map {
            SupervisorAppWebSocketConfiguration(guest: guest, token: token, socket: $0,
                                                coreVersion: coreVersion)
        } : nil
        let transport = try await SupervisorHTTPTransport.start(
            host: host, port: port, guest: guest, token: token,
            webSocket: webSocketConfig, handler: routeHandler
        )
        let socketURL: URL?
        let socketTransport: SupervisorHTTPTransport?
        if let socketDirectory {
            let path = socketDirectory.appendingPathComponent("supervisor.sock")
            do {
                socketTransport = try await SupervisorHTTPTransport.startGuestSocket(
                    path: path, token: token, webSocket: webSocketConfig, handler: routeHandler
                )
                socketURL = path
            } catch {
                try? await transport.stop()
                throw error
            }
        } else {
            socketTransport = nil
            socketURL = nil
        }
        return SupervisorAppGateway(transport: transport, socketTransport: socketTransport, socketURL: socketURL)
    }

    var port: Int? {
        get async { await transport.port }
    }

    var socket: URL? { socketURL }

    func stop() async throws {
        var failure: Error?
        if let socketTransport {
            do { try await socketTransport.stop() }
            catch { failure = error }
        }
        if let socketURL, FileManager.default.fileExists(atPath: socketURL.path) {
            try? FileManager.default.removeItem(at: socketURL)
        }
        do { try await transport.stop() }
        catch { if failure == nil { failure = error } }
        if let failure { throw failure }
    }

    static func stripVersion(_ request: SupervisorHTTPRequest) -> (SupervisorHTTPRequest, SupervisorAPIVersion) {
        guard request.target.hasPrefix("/v2/") else {
            return (request, .v1)
        }
        let stripped = SupervisorHTTPRequest(
            method: request.method,
            target: String(request.target.dropFirst(3)),
            range: request.range,
            body: request.body,
            upload: request.upload,
            contentType: request.contentType,
            accept: request.accept,
            upgrade: request.upgrade,
            forwardHeaders: request.forwardHeaders
        )
        return (stripped, .v2)
    }

    private enum Route {
        case supervisor(String)
        case core(String)
        case auth
        case services
        case discovery
    }

    private static func authorizedTarget(_ request: SupervisorHTTPRequest, slug: String,
                                         supervisorAPI: Bool, supervisorRole: SupervisorAppRole,
                                         homeAssistantAPI: Bool, authAPI: Bool,
                                         services: [SupervisorAppServiceAccess],
                                         discovery: [String]) -> Route? {
        guard request.upload == nil,
              let components = URLComponents(string: request.target),
              components.scheme == nil, components.host == nil,
              components.fragment == nil, components.percentEncodedPath == components.path else { return nil }
        let rawPath = components.path
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        guard !rawPath.contains("//"),
              !segments.contains(where: { $0 == "." || $0 == ".." || $0.contains("\\") }) else { return nil }

        let version: SupervisorAPIVersion
        let path: String
        if rawPath == "/v2" {
            return nil
        } else if rawPath.hasPrefix("/v2/") {
            version = .v2
            path = String(rawPath.dropFirst(3))
        } else {
            version = .v1
            path = rawPath
        }
        let versionPrefix = version == .v2 ? "/v2" : ""

        let corePrefixes = version == .v2 ? ["/core/api/"] : ["/core/api/", "/homeassistant/api/"]
        for prefix in corePrefixes where path.hasPrefix(prefix) {
            guard request.range == nil, homeAssistantAPI,
                  ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"].contains(request.method) else { return nil }
            let suffix = String(path.dropFirst(prefix.count))
            guard !suffix.hasPrefix("/"),
                  !suffix.lowercased().hasPrefix("hassio/"),
                  !suffix.lowercased().hasPrefix("hassio_"),
                  suffix.lowercased() != "hassio" else { return nil }
            let query = components.percentEncodedQuery.map { "?" + $0 } ?? ""
            return .core("/api/" + suffix + query)
        }
        let isBackupDownload = request.method == "GET" && path.hasPrefix("/backups/") && path.hasSuffix("/download")
        guard request.range == nil || isBackupDownload else { return nil }
        let queryString = components.percentEncodedQuery.map { "?" + $0 } ?? ""
        let isLogPath = path.hasSuffix("/logs") || path.hasSuffix("/logs/latest") || path.hasSuffix("/logs/follow")
            || path.contains("/logs/boots/")
        guard components.query == nil || isLogPath else { return nil }

        if path == "/auth", (request.method == "GET" || request.method == "POST") {
            if authAPI { return .auth }
            if supervisorAPI && supervisorRole == .admin { return .supervisor(versionPrefix + path) }
            return nil
        }
        if path.hasPrefix("/auth/") {
            guard supervisorAPI, supervisorRole == .admin,
                  ["GET", "POST", "DELETE"].contains(request.method) else { return nil }
            return .supervisor(versionPrefix + path)
        }
        if path == "/services", request.method == "GET" {
            return (!services.isEmpty || supervisorAPI) ? .services : nil
        }
        if path.hasPrefix("/services/") {
            let service = String(path.dropFirst("/services/".count))
            guard !service.isEmpty, !service.contains("/") else { return nil }
            if supervisorAPI && (supervisorRole == .manager || supervisorRole == .admin),
               ["GET", "POST", "DELETE"].contains(request.method) {
                return .supervisor(versionPrefix + path)
            }
            if request.method == "GET" {
                return services.contains(where: { $0.service == service }) ? .services : nil
            }
            if request.method == "POST" || request.method == "DELETE" {
                return services.contains(.init(service: service, role: .provide)) ? .services : nil
            }
            return nil
        }
        if path == "/discovery" {
            if supervisorAPI && (supervisorRole == .manager || supervisorRole == .admin),
               ["GET", "POST"].contains(request.method) {
                return .supervisor(versionPrefix + path)
            }
            if request.method == "GET" {
                return (!discovery.isEmpty || supervisorAPI) ? .discovery : nil
            }
            if request.method == "POST" {
                return !discovery.isEmpty ? .discovery : nil
            }
            return nil
        }
        if path.hasPrefix("/discovery/") {
            let uuid = String(path.dropFirst("/discovery/".count))
            guard !uuid.isEmpty, !uuid.contains("/") else { return nil }
            if supervisorAPI && (supervisorRole == .manager || supervisorRole == .admin),
               ["GET", "DELETE"].contains(request.method) {
                return .supervisor(versionPrefix + path)
            }
            if request.method == "GET" {
                return (!discovery.isEmpty || supervisorAPI) ? .discovery : nil
            }
            if request.method == "DELETE" {
                return !discovery.isEmpty ? .discovery : nil
            }
            return nil
        }
        if request.method == "GET" {
            let selfPrefix = version == .v2 ? "/apps" : "/addons"
            switch path {
            case "/supervisor/ping":
                return .supervisor(versionPrefix + path)
            case "\(selfPrefix)/self/info":
                return .supervisor("\(versionPrefix)\(selfPrefix)/\(slug)/info")
            case "\(selfPrefix)/self/options/config":
                return .supervisor("\(versionPrefix)\(selfPrefix)/\(slug)/options/config")
            default:
                break
            }
        }
        guard supervisorAPI else { return nil }
        let fullTarget = versionPrefix + path + queryString
        let infoPaths = version == .v2
            ? ["/info", "/core/info", "/supervisor/info", "/time/info",
               "/network/info", "/hardware/info", "/hardware/audio"]
            : ["/info", "/core/info", "/homeassistant/info", "/supervisor/info", "/time/info",
               "/network/info", "/hardware/info", "/hardware/audio"]
        if request.method == "GET", infoPaths.contains(path) {
            return .supervisor(fullTarget)
        }
        let allowsCore = [.homeassistant, .manager, .admin].contains(supervisorRole)
        let isCorePath = version == .v2
            ? path.hasPrefix("/core/")
            : (path.hasPrefix("/core/") || path.hasPrefix("/homeassistant/"))
        if allowsCore, isCorePath,
           ["GET", "POST", "PUT", "DELETE"].contains(request.method) {
            return .supervisor(fullTarget)
        }
        let allowsBackup = [.backup, .manager, .admin].contains(supervisorRole)
        if allowsBackup, (path == "/backups" || path.hasPrefix("/backups/")),
           ["GET", "POST", "DELETE"].contains(request.method) {
            return .supervisor(fullTarget)
        }
        let allowsManager = [.manager, .admin].contains(supervisorRole)
        if allowsManager, ["GET", "POST", "PUT", "DELETE"].contains(request.method) {
            let appPrefix = version == .v2 ? "/apps" : "/addons"
            let managerPrefixes = [
                "\(appPrefix)/", "/store/", "/jobs/", "/supervisor/", "/host/", "/os/",
                "/network/", "/hardware/", "/resolution/", "/security/", "/time/", "/ingress/"
            ]
            let managerExact = [appPrefix, "/store", "/jobs", "/mounts"]
            if managerExact.contains(path) || managerPrefixes.contains(where: { path.hasPrefix($0) }) {
                return .supervisor(fullTarget)
            }
        }
        return nil
    }
}
