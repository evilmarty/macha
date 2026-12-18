import Foundation

actor SupervisorIngress {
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
        return "/api/hassio_ingress/\(token)/\(ingress.entry)"
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        do {
            guard let target = URLComponents(string: request.target), target.scheme == nil, target.host == nil,
                  target.fragment == nil else { return .error(400, "Invalid ingress request") }
            if target.path == "/ingress/session" {
                guard request.method == "POST", target.query == nil,
                      let payload = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                      Set(payload.keys) == ["user_id"], let userID = payload["user_id"] as? String else {
                    return .error(400, "Invalid ingress session request")
                }
                return try json(["session": try await sessions.create(userID: userID)])
            }
            if target.path == "/ingress/validate_session" {
                guard request.method == "POST", target.query == nil,
                      let payload = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                      Set(payload.keys) == ["session"], let token = payload["session"] as? String else {
                    return .error(400, "Invalid ingress session request")
                }
                _ = try await sessions.validate(token, requiresAdmin: false)
                return try json([:])
            }
            if target.path == "/ingress/panels" {
                guard request.method == "GET", target.query == nil else {
                    return .error(400, "Invalid ingress panels request")
                }
                return try json(["panels": [String: String]()])
            }
            let prefix = "/ingress/"
            guard target.percentEncodedPath.hasPrefix(prefix),
                  let slash = target.percentEncodedPath.dropFirst(prefix.count).firstIndex(of: "/") else {
                return .error(404, "Ingress app not found")
            }
            let token = String(target.percentEncodedPath[target.percentEncodedPath.index(
                target.percentEncodedPath.startIndex, offsetBy: prefix.count)..<slash])
            guard let slug = tokens.first(where: { $0.value == token })?.key,
                  let runtime, let record = try await runtime.registry.get(slug), let ingress = record.ingress else {
                return .error(404, "Ingress app not found")
            }
            guard let cookie = request.forwardHeaders["cookie"],
                  let session = Self.sessionCookie(cookie) else {
                return .error(401, "Ingress session required")
            }
            let user = try await sessions.validate(session, requiresAdmin: ingress.admin)
            guard tokens[slug] == token,
                  let current = try await runtime.registry.get(slug), current == record,
                  self.runtime === runtime, tokens[slug] == token else {
                return .error(404, "Ingress app not found")
            }
            let path = String(target.percentEncodedPath[slash...])
            guard let decoded = path.removingPercentEncoding,
                  decoded.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\\") }) else {
                return .error(400, "Invalid ingress path")
            }
            guard request.upgrade == nil else { return .error(501, "Ingress WebSocket is unavailable") }
            let address = try await runtime.address(slug)
            guard tokens[slug] == token else { return .error(404, "Ingress app not found") }
            return try await proxy.forward(request, address: address, port: ingress.port, path: path,
                                           query: target.percentEncodedQuery, token: token, user: user)
        } catch is SupervisorIngressSessionError {
            return .error(401, "Ingress session is invalid or unauthorized")
        } catch SupervisorAppRuntimeError.notRunning {
            return .error(503, "App is not running")
        } catch {
            NSLog("macha: ingress request failed: %@", error.localizedDescription)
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
