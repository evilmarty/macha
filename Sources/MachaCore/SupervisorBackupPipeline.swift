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
    // for recovery if SupervisorBackupHookFailure or archive cleanup fails.
    static func archive(
        coreSocket: URL, image: Image, workspace: URL, config: URL, ssl: URL? = nil,
        folders: [SupervisorBackupFolder: URL] = [:],
        addons: [SupervisorAppBackup.StagedApp] = [],
        includeHomeAssistant: Bool = true,
        coreVersion: String = CoreVersion.minimumSupportedString,
        request: Data, maxArchiveBytes: UInt64
    ) async throws {
        _ = try await image.descriptor(for: .current).digest
        guard request.count <= 64 * 1024 else { throw ArchiveHelper.Error.requestTooLarge }
        if !includeHomeAssistant {
            try await BackupArchiveCreator.createWithTimeout(
                workspace: workspace, source: config, ssl: ssl, folders: folders,
                addons: addons, coreVersion: coreVersion, request: request, maximumBytes: maxArchiveBytes)
            return
        }
        try await SupervisorBackupHooks.perform(
            start: {
                _ = try await CoreSupervisorControl.run(
                    socket: coreSocket,
                    request: Data(#"{"operation":"start"}"#.utf8)
                )
            },
            archive: {
                try await BackupArchiveCreator.createWithTimeout(
                    workspace: workspace, source: config, ssl: ssl, folders: folders,
                    addons: addons, coreVersion: coreVersion, request: request, maximumBytes: maxArchiveBytes)
            },
            end: {
                _ = try await CoreSupervisorControl.run(
                    socket: coreSocket,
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
        coreSocket: URL, image: Image, config: URL, ssl: URL? = nil,
        folders: [SupervisorBackupFolder: URL] = [:],
        addons: [SupervisorAppBackup.StagedApp] = [],
        includeHomeAssistant: Bool = true,
        coreVersion: String = CoreVersion.minimumSupportedString,
        archiveRequest: Data, validationRequest: Data,
        maxArchiveBytes: UInt64
    ) async throws {
        guard job.kind == .backup, job.state == .running else { throw Error.invalidJob }
        let workspace = try await storage.workspace(job: job.id, slug: slug, location: location)
        let archiveWorkspace = workspace.appendingPathComponent("output", isDirectory: true)
        try await archive(coreSocket: coreSocket, image: image, workspace: archiveWorkspace, config: config,
                          ssl: ssl, folders: folders, addons: addons,
                          includeHomeAssistant: includeHomeAssistant,
                          coreVersion: coreVersion,
                          request: archiveRequest, maxArchiveBytes: maxArchiveBytes)
        let seal = try SupervisorRestorePipeline.seal(archiveWorkspace, maximumBytes: maxArchiveBytes)
        guard validationRequest.count <= 64 * 1024 else { throw ArchiveHelper.Error.requestTooLarge }
        let request = try JSONDecoder().decode(SupervisorRestorePipeline.ValidationRequest.self, from: validationRequest)
        let result = try await BackupArchiveValidator.validateWithTimeout(
            workspace: archiveWorkspace, seal: seal, password: request.password,
            maxEntries: request.maxEntries, maxBytes: request.maxBytes,
            currentCoreVersion: coreVersion)
        guard result.slug == slug else {
            throw Error.invalidValidationResult
        }
        let inspection = try SupervisorBackupMetadataInspector.inspect(
            workspace: archiveWorkspace, maxArchiveBytes: maxArchiveBytes)
        guard inspection.metadata.slug == slug, inspection.seal == seal else {
            throw Error.invalidValidationResult
        }
        try Task.checkCancellation()
        try await storage.publishInspected(job: job.id, provisional: slug, location: location,
                                           inspection: inspection, maxArchiveBytes: maxArchiveBytes)
    }
}
