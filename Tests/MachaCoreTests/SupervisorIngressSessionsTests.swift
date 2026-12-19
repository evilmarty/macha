import Foundation
import XCTest
@testable import MachaCore

final class SupervisorIngressSessionsTests: XCTestCase {
    private actor Users {
        var user: SupervisorIngressUser?
        init(_ user: SupervisorIngressUser?) { self.user = user }
        func get(_ id: String) -> SupervisorIngressUser? { user?.id == id ? user : nil }
        func set(_ user: SupervisorIngressUser?) { self.user = user }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 0)
        func now() -> Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
    }

    private func user(active: Bool = true, admin: Bool = true) -> SupervisorIngressUser {
        .init(id: "user", name: nil, username: nil, groups: [], active: active, admin: admin)
    }

    func testSessionExpiresAndIsRenewedByUse() async throws {
        let users = Users(user())
        let clock = Clock()
        let sessions = SupervisorIngressSessions(resolveUser: { await users.get($0) }, now: { clock.now() })
        let token = try await sessions.create(userID: "user")
        clock.advance(14 * 60)
        _ = try await sessions.validate(token, requiresAdmin: true)
        clock.advance(14 * 60)
        _ = try await sessions.validate(token, requiresAdmin: true)
        clock.advance(15 * 60)
        do {
            _ = try await sessions.validate(token, requiresAdmin: true)
            XCTFail("Expired session was accepted")
        } catch SupervisorIngressSessionError.invalidSession {}
    }

    func testUserChangesImmediatelyRevokeAccess() async throws {
        let users = Users(user())
        let sessions = SupervisorIngressSessions(resolveUser: { await users.get($0) })
        let token = try await sessions.create(userID: "user")
        await users.set(user(admin: false))
        do {
            _ = try await sessions.validate(token, requiresAdmin: true)
            XCTFail("Non-admin user was accepted")
        } catch SupervisorIngressSessionError.invalidUser {}
        _ = try await sessions.validate(token, requiresAdmin: false)
        await users.set(user(active: false))
        do {
            _ = try await sessions.validate(token, requiresAdmin: false)
            XCTFail("Inactive user was accepted")
        } catch SupervisorIngressSessionError.invalidSession {}
        await users.set(user())
        do {
            _ = try await sessions.validate(token, requiresAdmin: false)
            XCTFail("Revoked session was accepted")
        } catch SupervisorIngressSessionError.invalidSession {}
    }

    func testCreatesPlaceholderSessionWhenLookupTemporarilyFails() async throws {
        actor FailingUsers {
            var shouldFail = true
            let user = SupervisorIngressUser(id: "user", name: "User", username: "user",
                                             groups: ["system-admin"], active: true, admin: true)
            func resolve(_ id: String) throws -> SupervisorIngressUser? {
                if shouldFail { throw URLError(.timedOut) }
                return id == user.id ? user : nil
            }
            func recover() { shouldFail = false }
        }
        let users = FailingUsers()
        let sessions = SupervisorIngressSessions(resolveUser: { try await users.resolve($0) })
        let token = try await sessions.create(userID: "user")
        await users.recover()
        let resolved = try await sessions.validate(token, requiresAdmin: true)
        XCTAssertEqual(resolved.id, "user")
        XCTAssertTrue(resolved.admin)
    }
}
