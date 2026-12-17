import Containerization
import Foundation

enum CoreSupervisorControlError: LocalizedError {
    case failed(Int32)
    case cleanup(String)

    var errorDescription: String? {
        switch self {
        case .failed(let status): "The Core Supervisor command exited with status \(status)."
        case .cleanup(let message): "The Core Supervisor command could not be cleaned up: \(message)"
        }
    }
}

enum CoreSupervisorControl {
    static func run(
        in container: LinuxContainer, imageDigest: String, request: Data,
        output: any Writer, errors: any Writer, timeoutSeconds: Int64 = 90
    ) async throws {
        try Task.checkCancellation()
        let configuration = try ArchiveHelper.coreControlProcess(
            imageDigest: imageDigest, request: request, output: output, errors: errors
        )
        let process = try await container.exec("macha-control-\(UUID().uuidString.lowercased())",
                                               configuration: configuration)
        var startAttempted = false
        var completed = false
        let operation: Result<Void, any Error>
        do {
            try Task.checkCancellation()
            startAttempted = true
            try await process.start()
            let status = try await process.wait(timeoutInSeconds: timeoutSeconds)
            completed = true
            guard status.exitCode == 0 else { throw CoreSupervisorControlError.failed(status.exitCode) }
            try Task.checkCancellation()
            operation = .success(())
        } catch {
            operation = .failure(error)
        }
        let needsStop = startAttempted && !completed
        let cleanup = await Task.detached {
            var failures: [String] = []
            if needsStop {
                do { try await process.kill(.kill) }
                catch { failures.append(error.localizedDescription) }
            }
            do { try await process.delete() }
            catch { failures.append(error.localizedDescription) }
            return failures
        }.value
        if !cleanup.isEmpty {
            let detail: String
            if case .failure(let original) = operation {
                detail = "\(original.localizedDescription) Cleanup also failed: \(cleanup.joined(separator: " "))"
            } else {
                detail = cleanup.joined(separator: " ")
            }
            throw CoreSupervisorControlError.cleanup(detail)
        }
        try operation.get()
    }
}
