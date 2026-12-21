import Foundation

enum SupervisorIngressError: Error {
    case invalidRequest
    case notFound
    case unauthorized
    case forbidden
    case unavailable
}

actor SupervisorIngress {
    struct Destination: Sendable {
        let address: String
        let port: UInt16
        let path: String
        let query: String?
        let token: String
        let user: SupervisorIngressUser
        let stream: Bool
    }

    private let sessions: SupervisorIngressSessions
    private var runtime: SupervisorAppRuntime?
    private var tokens: [String: String] = [:]
    private let proxy = SupervisorIngressProxy()

    init(resolveUser: @escaping SupervisorIngressSessions.ResolveUser) {
        sessions = SupervisorIngressSessions(resolveUser: resolveUser)
    }

    func attach(_ runtime: SupervisorAppRuntime) {
        self.runtime = runtime
    }

    func detach() {
        runtime = nil
        tokens.removeAll()
    }

    func revoke(_ slug: String) {
        tokens.removeValue(forKey: slug)
    }

    func url(for record: SupervisorAppRecord) async throws -> String? {
        try await endpoints(for: record)?.url
    }

    func endpoints(for record: SupervisorAppRecord) async throws -> (entry: String, url: String)? {
        guard let ingress = record.ingress else { return nil }
        guard let runtime, try await runtime.registry.get(record.slug) == record, self.runtime === runtime else {
            throw SupervisorAppRegistryError.notFound
        }
        let token: String
        if let existing = tokens[record.slug] {
            token = existing
        } else {
            token = try SupervisorAppGateway.makeToken()
            tokens[record.slug] = token
        }
        let normalizedEntry = ingress.entry.drop(while: { $0 == "/" })
        let base = "/api/hassio_ingress/\(token)"
        return (entry: base, url: "\(base)/\(normalizedEntry)")
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        do {
            guard let target = URLComponents(string: request.target), target.scheme == nil, target.host == nil,
                target.fragment == nil
            else { return .error(400, "Invalid ingress request") }
            if target.path == "/ingress/session" {
                guard request.method == "POST", target.query == nil,
                    let payload = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                    Set(payload.keys) == ["user_id"], let userID = payload["user_id"] as? String
                else {
                    return .error(400, "Invalid ingress session request")
                }
                return try json(["session": try await sessions.create(userID: userID)])
            }
            if target.path == "/ingress/validate_session" {
                guard request.method == "POST", target.query == nil,
                    let payload = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                    Set(payload.keys) == ["session"], let token = payload["session"] as? String
                else {
                    return .error(400, "Invalid ingress session request")
                }
                _ = try await sessions.validate(token, requiresAdmin: false)
                return try json([:])
            }
            if target.path == "/ingress/panels" {
                guard request.method == "GET", target.query == nil else {
                    return .error(400, "Invalid ingress panels request")
                }
                guard let runtime else { throw SupervisorIngressError.unavailable }
                let records = try await runtime.registry.all()
                guard self.runtime === runtime else { throw SupervisorIngressError.unavailable }
                var panels: [String: [String: Any]] = [:]
                for record in records {
                    if let ingress = record.ingress {
                        panels[record.slug] = [
                            "title": ingress.title, "icon": ingress.icon,
                            "admin": ingress.admin, "enable": ingress.panel,
                        ]
                    }
                }
                return try json(["panels": panels])
            }
            let destination = try await authorize(request)
            guard request.upgrade == nil else { return .error(501, "Ingress WebSocket is unavailable") }
            return try await proxy.forward(
                request, address: destination.address, port: destination.port,
                path: destination.path, query: destination.query,
                token: destination.token, user: destination.user)
        } catch SupervisorIngressError.invalidRequest {
            return .error(400, "Invalid ingress request")
        } catch SupervisorIngressError.notFound {
            return .error(404, "Ingress app not found")
        } catch SupervisorIngressError.unauthorized {
            return .error(401, "Ingress session is invalid or unauthorized")
        } catch SupervisorIngressError.forbidden {
            return .error(403, "Ingress access is forbidden")
        } catch SupervisorIngressError.unavailable {
            return .error(503, "App is not running")
        } catch is SupervisorIngressSessionError {
            return .error(401, "Ingress session is invalid or unauthorized")
        } catch {
            UnifiedLogging.supervisor.error("ingress request failed: \(error.localizedDescription, privacy: .public)")
            return .error(502, "Ingress request failed")
        }
    }

    func authorize(_ request: SupervisorHTTPRequest) async throws -> Destination {
        guard let target = URLComponents(string: request.target), target.scheme == nil, target.host == nil,
            target.fragment == nil
        else { throw SupervisorIngressError.invalidRequest }
        let prefix = "/ingress/"
        guard target.percentEncodedPath.hasPrefix(prefix),
            let slash = target.percentEncodedPath.dropFirst(prefix.count).firstIndex(of: "/")
        else {
            throw SupervisorIngressError.notFound
        }
        let token = String(
            target.percentEncodedPath[
                target.percentEncodedPath.index(
                    target.percentEncodedPath.startIndex, offsetBy: prefix.count)..<slash])
        guard let slug = tokens.first(where: { $0.value == token })?.key,
            let runtime, let record = try await runtime.registry.get(slug), let ingress = record.ingress
        else {
            throw SupervisorIngressError.unavailable
        }
        guard let cookie = request.forwardHeaders["cookie"], let session = Self.sessionCookie(cookie) else {
            throw SupervisorIngressError.unauthorized
        }
        let user: SupervisorIngressUser
        do {
            user = try await sessions.validate(session, requiresAdmin: ingress.admin)
        } catch SupervisorIngressSessionError.invalidUser {
            throw SupervisorIngressError.forbidden
        } catch is SupervisorIngressSessionError {
            throw SupervisorIngressError.unauthorized
        }
        guard tokens[slug] == token,
            let current = try await runtime.registry.get(slug), current == record,
            self.runtime === runtime, tokens[slug] == token
        else {
            throw SupervisorIngressError.unavailable
        }
        let path = String(target.percentEncodedPath[slash...])
        guard let decoded = path.removingPercentEncoding,
            decoded.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\\") })
        else {
            throw SupervisorIngressError.invalidRequest
        }
        let address: String
        do { address = try await runtime.address(slug) } catch SupervisorAppRuntimeError.notRunning {
            throw SupervisorIngressError.unavailable
        }
        guard tokens[slug] == token, self.runtime === runtime else { throw SupervisorIngressError.unavailable }
        return Destination(
            address: address, port: ingress.port, path: path,
            query: target.percentEncodedQuery, token: token, user: user, stream: ingress.stream == true)
    }

    nonisolated static func authorizationError(_ error: Error) -> SupervisorHTTPResponse {
        switch error {
        case SupervisorIngressError.invalidRequest: return .error(400, "Invalid ingress request")
        case SupervisorIngressError.notFound: return .error(404, "Ingress app not found")
        case SupervisorIngressError.forbidden: return .error(403, "Ingress access is forbidden")
        case SupervisorIngressError.unauthorized, is SupervisorIngressSessionError:
            return .error(401, "Ingress session is invalid or unauthorized")
        case SupervisorIngressError.unavailable: return .error(503, "App is not running")
        default:
            UnifiedLogging.supervisor.error(
                "ingress authorization failed: \(error.localizedDescription, privacy: .public)")
            return .error(502, "Ingress request failed")
        }
    }

    private static func sessionCookie(_ cookie: String) -> String? {
        let values = cookie.split(separator: ";").compactMap { part -> String? in
            let item = part.trimmingCharacters(in: .whitespaces)
            guard item.hasPrefix("ingress_session=") else { return nil }
            return String(item.dropFirst("ingress_session=".count))
        }
        return values.count == 1 ? values[0] : nil
    }

    private func json(_ data: [String: Any]) throws -> SupervisorHTTPResponse {
        let bytes = try JSONSerialization.data(withJSONObject: ["result": "ok", "data": data])
        return SupervisorHTTPResponse(status: 200, contentType: "application/json", body: bytes)
    }
}
