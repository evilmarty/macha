import Containerization
import Foundation

enum SupervisorIngressUserLookup {
    private struct Result: Decodable {
        struct User: Decodable {
            let id: String
            let name: String?
            let username: String?
            let group_ids: [String]
            let is_active: Bool
        }
        let user: User?
    }

    static func resolve(_ id: String, core: @Sendable () async throws -> LinuxContainer,
                        imageDigest: String, errors: any Writer) async throws -> SupervisorIngressUser? {
        let output = ArchiveHelper.ValidationOutput(maximumSize: 64 * 1024)
        let request = try JSONSerialization.data(withJSONObject: ["operation": "ingress_user", "user_id": id])
        try await CoreSupervisorControl.run(in: core(), imageDigest: imageDigest,
                                            request: request, output: output, errors: errors)
        guard let user = try JSONDecoder().decode(Result.self, from: output.data()).user else { return nil }
        return SupervisorIngressUser(id: user.id, name: user.name, username: user.username,
                                     groups: user.group_ids, active: user.is_active,
                                     admin: user.group_ids.contains("system-admin"))
    }
}
