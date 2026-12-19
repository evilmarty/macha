import Foundation
import Security

// Each guest gets a separate listener and token. Never expose the Core socket
// or forward an app request directly to the trusted Supervisor router.
actor SupervisorAppGateway {
    private let transport: SupervisorHTTPTransport

    private init(transport: SupervisorHTTPTransport) {
        self.transport = transport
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
        let transport = try await SupervisorHTTPTransport.start(
            host: host, port: port, guest: guest, token: token,
            webSocket: homeAssistantAPI ? coreSocket.map {
                SupervisorAppWebSocketConfiguration(guest: guest, token: token, socket: $0,
                                                    coreVersion: coreVersion)
            } : nil
        ) { request in
            guard let route = authorizedTarget(request, slug: slug, supervisorAPI: supervisorAPI,
                                               supervisorRole: supervisorRole, homeAssistantAPI: homeAssistantAPI,
                                               authAPI: authAPI, services: services, discovery: discovery) else {
                return .error(403, "App operation is not permitted")
            }
            if request.target == "/addons/self/info", let selfInfoHandler {
                guard request.upgrade == nil else { return .error(400, "Invalid app request") }
                return await selfInfoHandler(request)
            }
            if request.target == "/addons/self/options/config" {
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
        return SupervisorAppGateway(transport: transport)
    }

    var port: Int? {
        get async { await transport.port }
    }

    func stop() async throws {
        try await transport.stop()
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
        guard request.range == nil, request.upload == nil,
              let components = URLComponents(string: request.target),
              components.scheme == nil, components.host == nil,
              components.fragment == nil, components.percentEncodedPath == components.path else { return nil }
        let path = components.path
        for prefix in ["/core/api/", "/homeassistant/api/"] where path.hasPrefix(prefix) {
            guard homeAssistantAPI,
                  ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"].contains(request.method) else { return nil }
            let suffix = String(path.dropFirst(prefix.count))
            let components = suffix.split(separator: "/", omittingEmptySubsequences: false)
            guard !suffix.hasPrefix("/"), !suffix.contains("//"),
                  !components.contains(where: { $0 == "." || $0 == ".." || $0.contains("\\") }),
                  !suffix.lowercased().hasPrefix("hassio/"),
                  !suffix.lowercased().hasPrefix("hassio_"),
                  suffix.lowercased() != "hassio" else { return nil }
            let query = URLComponents(string: request.target)?.percentEncodedQuery.map { "?" + $0 } ?? ""
            return .core("/api/" + suffix + query)
        }
        guard components.query == nil else { return nil }
        if path == "/auth", (request.method == "GET" || request.method == "POST") {
            return authAPI ? .auth : nil
        }
        if path == "/services", request.method == "GET" {
            return (!services.isEmpty || supervisorAPI) ? .services : nil
        }
        if path.hasPrefix("/services/") {
            let service = String(path.dropFirst("/services/".count))
            guard !service.isEmpty, !service.contains("/") else { return nil }
            if request.method == "GET" {
                return services.contains(where: { $0.service == service }) ? .services : nil
            }
            if request.method == "POST" || request.method == "DELETE" {
                return services.contains(.init(service: service, role: .provide)) ? .services : nil
            }
            return nil
        }
        if path == "/discovery" {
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
            if request.method == "GET" {
                return (!discovery.isEmpty || supervisorAPI) ? .discovery : nil
            }
            if request.method == "DELETE" {
                return !discovery.isEmpty ? .discovery : nil
            }
            return nil
        }
        if request.method == "POST", supervisorAPI, supervisorRole == .homeassistant,
           ["/core/check", "/core/restart", "/homeassistant/check", "/homeassistant/restart"].contains(path) {
            return .supervisor(path)
        }
        guard request.method == "GET" else { return nil }
        switch components.path {
        case "/supervisor/ping":
            return .supervisor(components.path)
        case "/addons/self/info":
            return .supervisor("/addons/\(slug)/info")
        case "/addons/self/options/config":
            return .supervisor("/addons/\(slug)/options/config")
        case "/info", "/core/info", "/homeassistant/info", "/supervisor/info", "/time/info", "/network/info",
             "/hardware/info", "/hardware/audio":
            return supervisorAPI ? .supervisor(components.path) : nil
        default:
            return nil
        }
    }
}
