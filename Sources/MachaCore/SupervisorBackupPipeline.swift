import Containerization
import Foundation

enum SupervisorBackupPipeline {
    enum Error: LocalizedError {
        case invalidJob
        case invalidValidationResult

        var errorDescription: String? {
            switch self {
            case .invalidJob: "The backup job is not running."
            case .invalidValidationResult: "The generated backup did not match its job."
            }
        }
    }

    // The caller must persist a running job before invoking this and retain it
    // for recovery if SupervisorBackupHookFailure or an isolated helper
    // cleanup failure is thrown.
    static func archive(
        coreSocket: URL, image: Image, snapshots: SnapshotManager,
        kernel: Kernel, initfs: Mount, runs: URL, workspace: URL, config: URL, ssl: URL? = nil,
        request: Data, output: any Writer, errors: any Writer
    ) async throws {
        try IsolatedBackupHelper.validateMounts(.archive, runs: runs, workspace: workspace, source: config)
        let imageDigest = try await image.descriptor(for: .current).digest
        _ = try ArchiveHelper.process(imageDigest: imageDigest, request: request,
                                      output: output, errors: errors)
        try await SupervisorBackupHooks.perform(
            start: {
                _ = try await CoreSupervisorControl.run(
                    socket: coreSocket, imageDigest: imageDigest,
                    request: Data(#"{"operation":"start"}"#.utf8)
                )
            },
            archive: {
                try await IsolatedBackupHelper.run(
                    .archive, image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
                    runs: runs, workspace: workspace, source: config, sslSource: ssl, request: request,
                    output: output, errors: errors
                )
            },
            end: {
                _ = try await CoreSupervisorControl.run(
                    socket: coreSocket, imageDigest: imageDigest,
                    request: Data(#"{"operation":"end"}"#.utf8)
                )
            }
        )
    }

    // The workspace must belong to this durably recorded job. A publication
    // error must be reconciled with storage before the job is completed.
    static func create(
        job: SupervisorJob, slug: String, storage: SupervisorBackupStorage,
        location: SupervisorBackupLocation = .local,
        coreSocket: URL, image: Image, snapshots: SnapshotManager,
        kernel: Kernel, initfs: Mount, runs: URL, config: URL, ssl: URL? = nil,
        archiveRequest: Data, validationRequest: Data,
        maxArchiveBytes: UInt64, output: any Writer, errors: any Writer
    ) async throws {
        guard job.kind == .backup, job.state == .running else { throw Error.invalidJob }
        let workspace = try await storage.workspace(job: job.id, slug: slug, location: location)
        let archiveWorkspace = workspace.appendingPathComponent("output", isDirectory: true)
        try await archive(coreSocket: coreSocket, image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
                          runs: runs, workspace: archiveWorkspace, config: config, ssl: ssl, request: archiveRequest,
                          output: output, errors: errors)
        let seal = try SupervisorRestorePipeline.seal(archiveWorkspace, maximumBytes: maxArchiveBytes)
        let validationOutput = ArchiveHelper.ValidationOutput()
        try await IsolatedBackupHelper.run(
            .validate, image: image, snapshots: snapshots, kernel: kernel, initfs: initfs, runs: runs,
            workspace: archiveWorkspace, source: nil, request: validationRequest,
            output: validationOutput, errors: errors
        )
        guard try JSONDecoder().decode(ValidationResult.self, from: validationOutput.data()).slug == slug else {
            throw Error.invalidValidationResult
        }
        let inspection = try await SupervisorBackupMetadataInspector.inspect(
            image: image, snapshots: snapshots, kernel: kernel, initfs: initfs, runs: runs,
            workspace: archiveWorkspace, maxArchiveBytes: maxArchiveBytes, errors: errors
        )
        guard inspection.metadata.slug == slug, inspection.seal == seal else {
            throw Error.invalidValidationResult
        }
        try Task.checkCancellation()
        try await storage.publishInspected(job: job.id, provisional: slug, location: location,
                                           inspection: inspection, maxArchiveBytes: maxArchiveBytes)
    }

    private struct ValidationResult: Decodable {
        let slug: String
    }

}
