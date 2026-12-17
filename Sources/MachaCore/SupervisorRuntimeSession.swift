import Containerization
import Darwin
import Foundation

// Owns the listener and service independently of the Core VM, so a restore
// can restart Core without interrupting the Supervisor job that requested it.
actor SupervisorRuntimeSession {
    let jobs: SupervisorJobs
    let storage: SupervisorBackupStorage
    let service: SupervisorBackupService
    let socket: URL
    let image: Image
    let snapshots: SnapshotManager
    let kernel: Kernel
    let initfs: Mount
    private let socketDirectory: URL
    private let transport: SupervisorHTTPTransport
    private var stopped = false

    private init(jobs: SupervisorJobs, storage: SupervisorBackupStorage,
                 service: SupervisorBackupService, image: Image, snapshots: SnapshotManager,
                 kernel: Kernel, initfs: Mount, socketDirectory: URL,
                 transport: SupervisorHTTPTransport) {
        self.jobs = jobs
        self.storage = storage
        self.service = service
        self.image = image
        self.snapshots = snapshots
        self.kernel = kernel
        self.initfs = initfs
        self.socketDirectory = socketDirectory
        socket = socketDirectory.appendingPathComponent("supervisor.sock")
        self.transport = transport
    }

    static func start(
        directory: URL, jobs: SupervisorJobs, storage: SupervisorBackupStorage,
        log: SupervisorLog, status: SupervisorStatusEndpoint, apps: SupervisorAppsEndpoint,
        core: @escaping @Sendable () async throws -> LinuxContainer,
        image: Image, snapshots: SnapshotManager, kernel: Kernel, initfs: Mount,
        limits: SupervisorBackupService.Limits, output: any Writer, errors: any Writer,
        notify: @escaping @Sendable (SupervisorJob) async throws -> Void,
        stopCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restartCore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        finalizeRestore: @escaping @Sendable (SupervisorJob) async throws -> Void,
        restoreNeedsAttention: @escaping SupervisorRestoreCoordinator.Attention
    ) async throws -> SupervisorRuntimeSession {
        guard let maximumArchiveBytes = Int64(exactly: limits.archiveBytes), maximumArchiveBytes > 0 else {
            throw SupervisorHTTPTransportError.invalidAddress
        }
        let uploads = directory.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let service = SupervisorBackupService(
            jobs: jobs, storage: storage, log: log, status: status, apps: apps, core: core,
            image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
            directory: directory, limits: limits, output: output, errors: errors, notify: notify,
            stopCore: stopCore, restartCore: restartCore, finalizeRestore: finalizeRestore,
            restoreNeedsAttention: restoreNeedsAttention
        )
        var template = Array("/tmp/macha-sv-XXXXXXXX".utf8CString)
        guard let path = mkdtemp(&template) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let socketDirectory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        do {
            let transport = try await SupervisorHTTPTransport.startPrivateSocket(
                directory: socketDirectory,
                uploads: .init(directory: uploads, maximumArchiveBytes: maximumArchiveBytes)
            ) { request in
                await service.router.response(to: request)
            }
            return SupervisorRuntimeSession(jobs: jobs, storage: storage, service: service,
                                            image: image, snapshots: snapshots, kernel: kernel, initfs: initfs,
                                            socketDirectory: socketDirectory, transport: transport)
        } catch {
            let original = error
            do { try removeSocketDirectory(socketDirectory) }
            catch { throw RuntimeError.cleanup("\(original.localizedDescription) Socket cleanup failed: \(error.localizedDescription)") }
            throw original
        }
    }

    func stop() async throws {
        guard !stopped else { return }
        try await transport.stop()
        try Self.removeSocketDirectory(socketDirectory)
        stopped = true
    }

    private static func removeSocketDirectory(_ directory: URL) throws {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw SupervisorHTTPTransportError.invalidSocketDirectory
        }
        var socket = stat()
        if fstatat(root, "supervisor.sock", &socket, AT_SYMLINK_NOFOLLOW) == 0 {
            guard socket.st_mode & S_IFMT == S_IFSOCK, socket.st_uid == getuid() else {
                throw SupervisorHTTPTransportError.invalidSocketDirectory
            }
            guard unlinkat(root, "supervisor.sock", 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else if errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard rmdir(directory.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
