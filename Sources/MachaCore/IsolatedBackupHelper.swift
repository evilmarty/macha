import Containerization
import Darwin
import Foundation

enum IsolatedBackupHelperError: LocalizedError {
    case invalidDirectory
    case invalidMounts
    case failed(Int32)
    case cleanup(String)

    var errorDescription: String? {
        switch self {
        case .invalidDirectory: "The backup helper directory is not private or is invalid."
        case .invalidMounts: "The backup helper mounts are invalid."
        case .failed(let status): "The backup helper exited with status \(status)."
        case .cleanup(let message): "The backup helper could not be cleaned up: \(message)"
        }
    }
}

enum IsolatedBackupHelper {
    enum Operation {
        case archive
        case validate
        case metadata
        case restore
    }

    // The caller must keep mount paths private and stable until this returns.
    // Restore and validation archives must be immutable; backup reads live data.
    static func run(
        _ operation: Operation, image: Image, snapshots: SnapshotManager,
        kernel: Kernel, initfs: Mount, runs: URL, workspace: URL, source: URL?,
        sslSource: URL? = nil, separateConfiguration: Bool = false,
        request: Data, output: any Writer, errors: any Writer
    ) async throws {
        try validateMounts(operation, runs: runs, workspace: workspace, source: source)
        guard !separateConfiguration || operation == .restore else { throw IsolatedBackupHelperError.invalidMounts }
        if let sslSource {
            guard operation == .restore || operation == .archive, let source else {
                throw IsolatedBackupHelperError.invalidMounts
            }
            try checkPrivateDirectory(sslSource)
            let sslPath = sslSource.resolvingSymlinksInPath().standardizedFileURL.path
            let workspacePath = workspace.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.path
            let runsPath = runs.resolvingSymlinksInPath().standardizedFileURL.path
            guard disjoint(sslPath, workspacePath), disjoint(sslPath, sourcePath),
                  disjoint(sslPath, runsPath) else { throw IsolatedBackupHelperError.invalidMounts }
        }
        let imageDigest = try await image.descriptor(for: .current).digest
        var process: LinuxProcessConfiguration
        switch operation {
        case .archive:
            process = try ArchiveHelper.process(imageDigest: imageDigest, request: request,
                                                output: output, errors: errors)
        case .validate:
            process = try ArchiveHelper.restoreValidationProcess(imageDigest: imageDigest, request: request,
                                                                 output: output, errors: errors)
        case .metadata:
            guard request.isEmpty else { throw IsolatedBackupHelperError.invalidMounts }
            process = try ArchiveHelper.metadataProcess(imageDigest: imageDigest, output: output, errors: errors)
        case .restore:
            process = try ArchiveHelper.restoreProcess(imageDigest: imageDigest, request: request,
                                                        output: output, errors: errors)
        }
        if operation == .archive, sslSource != nil {
            process.environmentVariables.append("MACHA_SEPARATE_SSL=1")
        }
        let restoreMount: (Mount, String)?
        if operation == .restore {
            let parent = Mount.share(source: workspace.deletingLastPathComponent().path,
                                     destination: "/run/macha-backup-parent")
            restoreMount = (parent, try parent.tagHash)
        } else {
            restoreMount = nil
        }
        try Task.checkCancellation()
        let identifier = UUID()
        let id = "macha-backup-\(identifier.uuidString.lowercased())"
        let rootPath = runs.appendingPathComponent("\(identifier.uuidString).ext4")
        let rootfs = try await snapshots.clone(image, to: rootPath)
        let vmm = VZVirtualMachineManager(kernel: kernel, initialFilesystem: initfs)
        var config = LinuxContainer.Configuration()
        config.process = process
        if let (parent, tag) = restoreMount {
            config.mounts.append(parent)
            let candidate = "/run/virtiofs/\(tag)/candidate"
            if separateConfiguration {
                try checkPrivateDirectory(workspace.appendingPathComponent("homeassistant"))
                try checkPrivateDirectory(workspace.appendingPathComponent(".macha-ssl"))
            }
            config.mounts.append(.any(type: "none", source: separateConfiguration ? "\(candidate)/homeassistant" : candidate,
                                      destination: "/run/macha-backup-work", options: ["bind"]))
            if separateConfiguration {
                config.mounts.append(.any(type: "none", source: "\(candidate)/.macha-ssl",
                                          destination: "/run/macha-target-ssl", options: ["bind"]))
            }
            config.maskedPaths.append("/run/macha-backup-parent")
        } else {
            config.mounts.append(.share(source: workspace.path, destination: "/run/macha-backup-work",
                                        options: operation == .validate || operation == .metadata ? ["ro"] : []))
        }
        if let source {
            config.mounts.append(.share(source: source.path, destination: "/run/macha-backup-source",
                                        options: ["ro"]))
        }
        if let sslSource {
            config.mounts.append(.share(source: sslSource.path, destination: "/run/macha-original-ssl",
                                        options: ["ro"]))
        }
        let container: LinuxContainer
        do {
            container = try LinuxContainer(id, rootfs: rootfs, vmm: vmm,
                vm: VMResources(cpus: 2, memoryInBytes: 512 * 1024 * 1024 + VMResources.guestMemoryOverhead),
                configuration: config)
        } catch {
            let original = error
            do { try FileManager.default.removeItem(at: rootPath) }
            catch {
                throw IsolatedBackupHelperError.cleanup(
                    "\(original.localizedDescription) Cleanup also failed: \(error.localizedDescription)"
                )
            }
            throw original
        }
        var creationAttempted = false
        var created = false
        let operationResult: Result<Void, any Error>
        do {
            try Task.checkCancellation()
            creationAttempted = true
            try await container.create()
            created = true
            try Task.checkCancellation()
            try await container.start()
            let status = try await container.wait(timeoutInSeconds: 600)
            guard status.exitCode == 0 else { throw IsolatedBackupHelperError.failed(status.exitCode) }
            try Task.checkCancellation()
            operationResult = .success(())
        } catch {
            operationResult = .failure(error)
        }
        if created {
            do {
                try await Task.detached { try await container.stop() }.value
                try FileManager.default.removeItem(at: rootPath)
            } catch {
                if case .failure(let original) = operationResult {
                    throw IsolatedBackupHelperError.cleanup(
                        "\(original.localizedDescription) Cleanup also failed: \(error.localizedDescription)"
                    )
                }
                throw IsolatedBackupHelperError.cleanup(error.localizedDescription)
            }
        } else if creationAttempted {
            if case .failure(let original) = operationResult {
                throw IsolatedBackupHelperError.cleanup(
                    "\(original.localizedDescription) Guest shutdown could not be verified."
                )
            }
            throw IsolatedBackupHelperError.cleanup("Guest shutdown could not be verified.")
        } else {
            do {
                try FileManager.default.removeItem(at: rootPath)
            } catch {
                throw IsolatedBackupHelperError.cleanup(error.localizedDescription)
            }
        }
        try operationResult.get()
    }

    static func validateMounts(_ operation: Operation, runs: URL, workspace: URL, source: URL?) throws {
        try checkPrivateDirectory(runs)
        try checkPrivateDirectory(workspace)
        guard (operation == .validate || operation == .metadata) == (source == nil) else {
            throw IsolatedBackupHelperError.invalidMounts
        }
        let runsPath = runs.resolvingSymlinksInPath().standardizedFileURL.path
        let workspacePath = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        let mountPath: String
        if operation == .restore {
            let parent = workspace.deletingLastPathComponent()
            try checkPrivateDirectory(parent)
            guard workspace.lastPathComponent == "candidate",
                  try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["candidate"] else {
                throw IsolatedBackupHelperError.invalidMounts
            }
            mountPath = parent.resolvingSymlinksInPath().standardizedFileURL.path
        } else {
            mountPath = workspacePath
        }
        guard disjoint(runsPath, mountPath) else {
            throw IsolatedBackupHelperError.invalidMounts
        }
        if let source {
            try checkPrivateDirectory(source)
            let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.path
            guard disjoint(sourcePath, mountPath), disjoint(sourcePath, runsPath) else {
                throw IsolatedBackupHelperError.invalidMounts
            }
        }
    }

    private static func checkPrivateDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw IsolatedBackupHelperError.invalidDirectory
        }
    }

    private static func disjoint(_ first: String, _ second: String) -> Bool {
        first != second && !first.hasPrefix(second + "/") && !second.hasPrefix(first + "/")
    }
}
