import Containerization
import Foundation

enum SupervisorIngressUserLookup {
    private struct Result: Decodable {
        struct User: Decodable {
            let id: String
            let name: String?
            let username: String?
            let groupIDs: [String]
            let isActive: Bool

            enum CodingKeys: String, CodingKey {
                case id
                case name
                case username
                case groupIDs = "group_ids"
                case isActive = "is_active"
            }
        }
        let user: User?
    }

    static func resolve(
        _ id: String, core: @Sendable () async throws -> LinuxContainer,
        socket: URL
    ) async throws -> SupervisorIngressUser? {
        _ = try await core()
        let request = try JSONSerialization.data(withJSONObject: ["operation": "ingress_user", "user_id": id])
        let output = try await CoreSupervisorControl.run(socket: socket, request: request)
        guard let user = try JSONDecoder().decode(Result.self, from: output).user else { return nil }
        return SupervisorIngressUser(
            id: user.id, name: user.name, username: user.username,
            groups: user.groupIDs, active: user.isActive,
            admin: user.groupIDs.contains("system-admin"))
    }
}
