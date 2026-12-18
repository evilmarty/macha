import Darwin
import Foundation

enum SupervisorIngressProxyError: Error {
    case invalidRequest
    case invalidResponse
    case responseTooLarge
}

final class SupervisorIngressProxy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let maximumResponseBytes = 16 * 1024 * 1024

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func forward(_ request: SupervisorHTTPRequest, address: String, port: UInt16,
                 path: String, query: String?, token: String,
                 user: SupervisorIngressUser) async throws -> SupervisorHTTPResponse {
        var parsed = in_addr()
        guard inet_pton(AF_INET, address, &parsed) == 1, parsed.s_addr != 0,
              ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"].contains(request.method) else {
            throw SupervisorIngressProxyError.invalidRequest
        }
        var target = URLComponents()
        target.scheme = "http"
        target.host = address
        target.port = Int(port)
        target.percentEncodedPath = path
        target.percentEncodedQuery = query
        guard let url = target.url else { throw SupervisorIngressProxyError.invalidRequest }
        var upstream = URLRequest(url: url)
        upstream.httpMethod = request.method
        if !request.body.isEmpty { upstream.httpBody = request.body }
        if let contentType = request.contentType { upstream.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let accept = request.accept { upstream.setValue(accept, forHTTPHeaderField: "Accept") }
        if let range = request.range { upstream.setValue(range, forHTTPHeaderField: "Range") }
        if let cookie = request.forwardHeaders["cookie"] {
            let appCookies = cookie.split(separator: ";").map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.hasPrefix("ingress_session=") }.joined(separator: "; ")
            if !appCookies.isEmpty { upstream.setValue(appCookies, forHTTPHeaderField: "Cookie") }
        }
        for name in ["user-agent", "origin", "referer", "if-modified-since",
                     "if-none-match", "x-requested-with", "x-forwarded-for", "x-forwarded-host",
                     "x-forwarded-proto"] {
            if let value = request.forwardHeaders[name] { upstream.setValue(value, forHTTPHeaderField: name) }
        }
        let ingressPath = "/api/hassio_ingress/\(token)"
        upstream.setValue(ingressPath, forHTTPHeaderField: "X-Ingress-Path")
        upstream.setValue(ingressPath, forHTTPHeaderField: "X-Forwarded-Prefix")
        upstream.setValue(user.id, forHTTPHeaderField: "X-Remote-User-Id")
        if let name = user.name { upstream.setValue(name, forHTTPHeaderField: "X-Remote-User-Display-Name") }
        if let username = user.username { upstream.setValue(username, forHTTPHeaderField: "X-Remote-User-Name") }
        upstream.setValue(user.groups.joined(separator: ","), forHTTPHeaderField: "X-Remote-User-Groups")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, result) = try await session.bytes(for: upstream)
        guard let response = result as? HTTPURLResponse else { throw SupervisorIngressProxyError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumResponseBytes else { throw SupervisorIngressProxyError.responseTooLarge }
            data.append(byte)
        }
        var headers: [String: String] = [:]
        for name in ["cache-control", "content-disposition", "content-range", "etag", "last-modified",
                     "location", "set-cookie", "vary", "www-authenticate"] {
            if let value = response.value(forHTTPHeaderField: name) { headers[name] = value }
        }
        return SupervisorHTTPResponse(status: response.statusCode,
                                      contentType: response.value(forHTTPHeaderField: "Content-Type")
                                        ?? "application/octet-stream",
                                      body: data, headers: headers)
    }
}
