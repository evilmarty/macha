import Foundation

struct SupervisorIngressUser: Equatable, Sendable {
    let id: String
    let name: String?
    let username: String?
    let groups: [String]
    let active: Bool
    let admin: Bool
}

enum SupervisorIngressSessionError: Error {
    case invalidUser
    case invalidSession
    case capacity
}

actor SupervisorIngressSessions {
    typealias ResolveUser = @Sendable (String) async throws -> SupervisorIngressUser?

    private struct Session {
        let userID: String
        var expires: Date
    }

    private let resolveUser: ResolveUser
    private let now: @Sendable () -> Date
    private var sessions: [String: Session] = [:]
    private let lifetime: TimeInterval = 15 * 60
    private let maximumSessions = 1024

    init(resolveUser: @escaping ResolveUser, now: @escaping @Sendable () -> Date = { Date() }) {
        self.resolveUser = resolveUser
        self.now = now
    }

    func create(userID: String) async throws -> String {
        guard !userID.isEmpty else {
            throw SupervisorIngressSessionError.invalidUser
        }
        do {
            if let user = try await resolveUser(userID), user.id != userID || !user.active {
                throw SupervisorIngressSessionError.invalidUser
            }
        } catch let error as SupervisorIngressSessionError {
            throw error
        } catch {
            // Core user lookup failed temporarily; create a placeholder session and resolve on first use.
        }
        let current = now()
        sessions = sessions.filter { $0.value.expires > current }
        guard sessions.count < maximumSessions else { throw SupervisorIngressSessionError.capacity }
        let token = try SupervisorAppGateway.makeToken()
        guard sessions[token] == nil else { throw SupervisorIngressSessionError.capacity }
        sessions[token] = Session(userID: userID, expires: current.addingTimeInterval(lifetime))
        return token
    }

    func validate(_ token: String, requiresAdmin: Bool) async throws -> SupervisorIngressUser {
        let current = now()
        guard let session = sessions[token], session.expires > current else {
            sessions.removeValue(forKey: token)
            throw SupervisorIngressSessionError.invalidSession
        }
        guard let user = try await resolveUser(session.userID), user.id == session.userID, user.active else {
            sessions.removeValue(forKey: token)
            throw SupervisorIngressSessionError.invalidSession
        }
        guard !requiresAdmin || user.admin else { throw SupervisorIngressSessionError.invalidUser }
        // Resolution can suspend while another request invalidates the session.
        guard let latest = sessions[token], latest.userID == session.userID, latest.expires > now() else {
            throw SupervisorIngressSessionError.invalidSession
        }
        sessions[token]?.expires = now().addingTimeInterval(lifetime)
        return user
    }
}
