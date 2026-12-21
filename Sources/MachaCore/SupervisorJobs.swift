import Darwin
import Foundation

struct SupervisorJob: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case backup, restore, importBackup, deleteBackup, coreUpdate
        case appInstall, appUpdate, appRebuild, appRemove, appStart, appStop, appRestart, appOptions

        var isApp: Bool {
            switch self {
            case .appInstall, .appUpdate, .appRebuild, .appRemove, .appStart, .appStop, .appRestart, .appOptions: true
            default: false
            }
        }
    }

    enum State: String, Codable, Sendable {
        case running, succeeded, failed
    }

    let id: UUID
    let kind: Kind
    let created: Date
    let version: Int
    var state: State
    var reference: String?
    var error: String?
    var notificationDelivered: Bool? = nil
    var progress: Int? = nil
    var stage: String? = nil

    var hexID: String {
        id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

enum SupervisorJobError: LocalizedError {
    case busy
    case recoveryRequired
    case invalidTransition
    case invalidRecord
    case invalidDirectory
    case inUse
    case storageUnavailable
    case jobRunning
    case invalidCondition

    var errorDescription: String? {
        switch self {
        case .busy: "Another backup or restore is running."
        case .recoveryRequired: "An interrupted backup or restore requires recovery."
        case .invalidTransition: "The backup or restore job cannot make that transition."
        case .invalidRecord: "A stored backup or restore job is invalid."
        case .invalidDirectory: "The backup job directory is not private or is invalid."
        case .inUse: "Backup job storage is already open."
        case .storageUnavailable: "Backup job storage failed; reopen it before continuing."
        case .jobRunning: "The job is still running and cannot be removed."
        case .invalidCondition: "Unsupported job condition."
        }
    }
}

actor SupervisorJobs {
    static let supportedConditions: Set<String> = [
        "auto_update",
        "free_space",
        "haos",
        "healthy",
        "internet_host",
        "internet_system",
        "mount_available",
        "os_agent",
        "plugins_updated",
        "running",
        "supervisor_updated",
    ]

    private struct OptionsRecord: Codable {
        let version: Int
        var ignoreConditions: [String]
    }

    private static let optionsFilename = ".options.plist"

    private var directoryFD: Int32
    private let report: @Sendable (String) -> Void
    private let onProgressChange: @Sendable (SupervisorJob?) -> Void
    private var jobs: [UUID: SupervisorJob]
    private var ignoreConditions: [String]
    private var activeID: UUID?
    private var lifecyclePermit: UUID?
    private var recoveryRequired: Bool
    private var storageFailed = false

    // The caller must durably create this private directory before opening it.
    init(
        directory: URL,
        report: @escaping @Sendable (String) -> Void = { _ in },
        onProgressChange: @escaping @Sendable (SupervisorJob?) -> Void = { _ in }
    ) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Self.posixError() }
            guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
                throw SupervisorJobError.invalidDirectory
            }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw SupervisorJobError.inUse }
                throw Self.posixError()
            }
            var loaded: [UUID: SupervisorJob] = [:]
            var loadedOptions: [String] = []
            var active: UUID?
            var pending: SupervisorJob?
            var removedTemporary = false
            for name in try Self.names(directoryFD: fd) {
                if Self.isTemporaryName(name) {
                    guard unlinkat(fd, name, 0) == 0 else { throw Self.posixError() }
                    removedTemporary = true
                    continue
                }
                if name == Self.optionsFilename {
                    let options = try Self.readRecord(OptionsRecord.self, name: name, directoryFD: fd)
                    guard options.version == 1,
                        options.ignoreConditions.allSatisfy({ Self.supportedConditions.contains($0) })
                    else {
                        throw SupervisorJobError.invalidRecord
                    }
                    loadedOptions = options.ignoreConditions
                    continue
                }
                if name == ".pending" {
                    let job = try Self.read(name: name, directoryFD: fd)
                    guard Self.valid(job), job.state == .running else {
                        throw SupervisorJobError.invalidRecord
                    }
                    pending = job
                    continue
                }
                guard name.hasSuffix(".plist"),
                    let id = UUID(uuidString: String(name.dropLast(6))),
                    Self.filename(id) == name
                else {
                    throw SupervisorJobError.invalidRecord
                }
                let job = try Self.read(name: name, directoryFD: fd)
                guard job.id == id, Self.valid(job), loaded[id] == nil else {
                    throw SupervisorJobError.invalidRecord
                }
                if job.state == .running {
                    guard active == nil else { throw SupervisorJobError.invalidRecord }
                    active = id
                }
                loaded[id] = job
            }
            if removedTemporary && fsync(fd) != 0 { throw Self.posixError() }
            if let pending {
                if let existing = loaded[pending.id] {
                    guard existing.kind == pending.kind, existing.created == pending.created else {
                        throw SupervisorJobError.invalidRecord
                    }
                }
                guard active == nil || active == pending.id else {
                    throw SupervisorJobError.invalidRecord
                }
                loaded[pending.id] = pending
                active = pending.id
            }
            directoryFD = fd
            self.report = report
            self.onProgressChange = onProgressChange
            jobs = loaded
            ignoreConditions = loadedOptions
            activeID = active
            recoveryRequired = active != nil
        } catch {
            close(fd)
            throw error
        }
    }

    deinit {
        if directoryFD >= 0 {
            Darwin.close(directoryFD)
        }
    }

    func closeStorage() {
        if directoryFD >= 0 {
            Darwin.close(directoryFD)
            directoryFD = -1
        }
        storageFailed = true
    }

    func start(_ kind: SupervisorJob.Kind) throws -> SupervisorJob {
        try ensureAvailable()
        guard !recoveryRequired else { throw SupervisorJobError.recoveryRequired }
        guard activeID == nil, lifecyclePermit == nil else { throw SupervisorJobError.busy }
        let job = SupervisorJob(
            id: UUID(), kind: kind, created: Date(), version: 1,
            state: .running, reference: nil, error: nil)
        guard jobs[job.id] == nil else { throw SupervisorJobError.invalidRecord }
        try save(job, recovering: false)
        jobs[job.id] = job
        activeID = job.id
        onProgressChange(job)
        report("Supervisor job \(job.id.uuidString.lowercased()) \(kind.rawValue) started.")
        return job
    }

    func beginLifecycleChange() throws -> UUID {
        try ensureAvailable()
        guard !recoveryRequired else { throw SupervisorJobError.recoveryRequired }
        guard activeID == nil, lifecyclePermit == nil else { throw SupervisorJobError.busy }
        let permit = UUID()
        lifecyclePermit = permit
        return permit
    }

    func endLifecycleChange(_ permit: UUID) throws {
        guard lifecyclePermit == permit else { throw SupervisorJobError.invalidTransition }
        lifecyclePermit = nil
    }

    func authorizeLifecycleChange(_ permit: UUID) throws {
        try ensureAvailable()
        guard !recoveryRequired else { throw SupervisorJobError.recoveryRequired }
        guard lifecyclePermit == permit, activeID == nil else { throw SupervisorJobError.invalidTransition }
    }

    func authorizeRestoreLifecycle(_ id: UUID) throws {
        try ensureAvailable()
        guard !recoveryRequired else { throw SupervisorJobError.recoveryRequired }
        guard activeID == id, jobs[id]?.kind == .restore, jobs[id]?.state == .running,
            lifecyclePermit == nil
        else { throw SupervisorJobError.invalidTransition }
    }

    func authorizeCoreUpdateLifecycle(_ id: UUID) throws {
        try ensureAvailable()
        guard !recoveryRequired else { throw SupervisorJobError.recoveryRequired }
        guard activeID == id, jobs[id]?.kind == .coreUpdate, jobs[id]?.state == .running,
            lifecyclePermit == nil
        else { throw SupervisorJobError.invalidTransition }
    }

    func updateProgress(_ id: UUID, progress: Int, stage: String? = nil) -> SupervisorJob? {
        guard activeID == id, var job = jobs[id], job.state == .running else { return nil }
        let clamped = min(max(progress, 0), 100)
        if job.progress == clamped && job.stage == stage {
            return job
        }
        job.progress = clamped
        job.stage = stage
        jobs[id] = job
        onProgressChange(job)
        return job
    }

    func updateActiveProgress(_ progress: Int, stage: String? = nil) -> SupervisorJob? {
        guard let activeID else { return nil }
        return updateProgress(activeID, progress: progress, stage: stage)
    }

    func get(_ id: UUID) throws -> SupervisorJob? {
        try ensureAvailable()
        return jobs[id]
    }

    func reported(_ id: UUID) throws -> SupervisorJob? {
        guard var job = try get(id) else { return nil }
        if id == activeID, job.kind == .restore, job.state == .succeeded {
            job.state = .running
            job.reference = nil
            job.error = nil
            job.notificationDelivered = nil
        }
        return job
    }

    func currentReported() throws -> [SupervisorJob] {
        try ensureAvailable()
        guard let activeID, let job = try reported(activeID) else { return [] }
        return [job]
    }

    func currentIgnoreConditions() throws -> [String] {
        try ensureAvailable()
        return ignoreConditions
    }

    func setIgnoreConditions(_ conditions: [String]) throws {
        try ensureAvailable()
        var normalized: [String] = []
        var seen: Set<String> = []
        for condition in conditions {
            guard Self.supportedConditions.contains(condition) else {
                throw SupervisorJobError.invalidCondition
            }
            if seen.insert(condition).inserted {
                normalized.append(condition)
            }
        }
        let record = OptionsRecord(version: 1, ignoreConditions: normalized)
        do {
            let data = try PropertyListEncoder().encode(record)
            try writeData(data, to: Self.optionsFilename)
        } catch {
            storageFailed = true
            throw error
        }
        ignoreConditions = normalized
    }

    func resetOptions() throws {
        try setIgnoreConditions([])
    }

    func remove(_ id: UUID) throws -> Bool {
        try ensureAvailable()
        guard let job = jobs[id] else { return false }
        guard id != activeID, job.state != .running else {
            throw SupervisorJobError.jobRunning
        }
        do {
            if unlinkat(directoryFD, Self.filename(id), 0) != 0 && errno != ENOENT {
                throw Self.posixError()
            }
            guard fsync(directoryFD) == 0 else { throw Self.posixError() }
        } catch {
            storageFailed = true
            throw error
        }
        jobs.removeValue(forKey: id)
        return true
    }

    func interrupted() throws -> SupervisorJob? {
        try ensureAvailable()
        guard recoveryRequired, let activeID else { return nil }
        return jobs[activeID]
    }

    func requireRecovery(_ id: UUID) throws {
        try ensureAvailable()
        guard activeID == id, jobs[id]?.state == .running else {
            throw SupervisorJobError.invalidTransition
        }
        recoveryRequired = true
        onProgressChange(nil)
        report("Supervisor job \(id.uuidString.lowercased()) requires recovery.")
    }

    func pendingNotifications() throws -> [SupervisorJob] {
        try ensureAvailable()
        return jobs.values.filter {
            $0.id != activeID && $0.state != .running && $0.notificationDelivered != true
        }.sorted { $0.created < $1.created }
    }

    // Send the event first. A crash before this durable acknowledgement may
    // send it again, so consumers must tolerate duplicate completion events.
    func acknowledgeNotification(_ id: UUID) throws {
        try ensureAvailable()
        guard var job = jobs[id], job.state != .running else {
            throw SupervisorJobError.invalidTransition
        }
        if job.notificationDelivered == true { return }
        job.notificationDelivered = true
        do {
            try write(job, to: Self.filename(id))
        } catch {
            storageFailed = true
            throw error
        }
        jobs[id] = job
    }

    func succeed(_ id: UUID, reference: String) throws -> SupervisorJob {
        guard !reference.isEmpty else { throw SupervisorJobError.invalidTransition }
        return try finish(id, state: .succeeded, reference: reference, error: nil, recovering: false)
    }

    func succeedRestore(_ id: UUID) throws -> SupervisorJob {
        try ensureAvailable()
        guard jobs[id]?.kind == .restore else { throw SupervisorJobError.invalidTransition }
        return try finish(id, state: .succeeded, reference: nil, error: nil, recovering: false)
    }

    func succeedRestoreForFinalization(_ id: UUID) throws -> SupervisorJob {
        try ensureAvailable()
        guard jobs[id]?.kind == .restore else { throw SupervisorJobError.invalidTransition }
        return try finish(
            id, state: .succeeded, reference: nil, error: nil,
            recovering: false, holdSlot: true)
    }

    func requireFinalizationRecovery(_ id: UUID) throws {
        try ensureAvailable()
        guard activeID == id, jobs[id]?.kind == .restore, jobs[id]?.state == .succeeded else {
            throw SupervisorJobError.invalidTransition
        }
        recoveryRequired = true
        onProgressChange(nil)
    }

    func completeRestoreFinalization(_ id: UUID) throws {
        try ensureAvailable()
        guard activeID == id, jobs[id]?.kind == .restore, jobs[id]?.state == .succeeded else {
            throw SupervisorJobError.invalidTransition
        }
        activeID = nil
        recoveryRequired = false
        onProgressChange(nil)
    }

    func completeRestoreFinalizationIfHeld(_ id: UUID) throws {
        try ensureAvailable()
        guard activeID != nil else { return }
        try completeRestoreFinalization(id)
    }

    func fail(_ id: UUID, message: String) throws -> SupervisorJob {
        guard !message.isEmpty else { throw SupervisorJobError.invalidTransition }
        return try finish(id, state: .failed, reference: nil, error: message, recovering: false)
    }

    // Call only after the interrupted operation's hooks and storage are reconciled.
    func failAfterRecovery(_ id: UUID, message: String) throws -> SupervisorJob {
        guard !message.isEmpty else { throw SupervisorJobError.invalidTransition }
        return try finish(id, state: .failed, reference: nil, error: message, recovering: true)
    }

    func succeedAfterRecovery(_ id: UUID, reference: String) throws -> SupervisorJob {
        guard !reference.isEmpty else { throw SupervisorJobError.invalidTransition }
        return try finish(id, state: .succeeded, reference: reference, error: nil, recovering: true)
    }

    func succeedRestoreAfterRecovery(_ id: UUID) throws -> SupervisorJob {
        try ensureAvailable()
        guard jobs[id]?.kind == .restore else { throw SupervisorJobError.invalidTransition }
        return try finish(id, state: .succeeded, reference: nil, error: nil, recovering: true)
    }

    func succeedRestoreAfterRecoveryForFinalization(_ id: UUID) throws -> SupervisorJob {
        try ensureAvailable()
        guard jobs[id]?.kind == .restore else { throw SupervisorJobError.invalidTransition }
        return try finish(
            id, state: .succeeded, reference: nil, error: nil,
            recovering: true, holdSlot: true)
    }

    private func finish(
        _ id: UUID, state: SupervisorJob.State, reference: String?,
        error: String?, recovering: Bool, holdSlot: Bool = false
    ) throws -> SupervisorJob {
        try ensureAvailable()
        guard recoveryRequired == recovering else {
            throw recoveryRequired ? SupervisorJobError.recoveryRequired : SupervisorJobError.invalidTransition
        }
        guard id == activeID, var job = jobs[id], job.state == .running else {
            throw SupervisorJobError.invalidTransition
        }
        job.state = state
        job.reference = reference
        job.error = error
        if job.kind == .importBackup || job.kind == .deleteBackup { job.notificationDelivered = true }
        guard Self.valid(job) else { throw SupervisorJobError.invalidTransition }
        try save(job, recovering: recovering)
        jobs[id] = job
        if !holdSlot {
            activeID = nil
            onProgressChange(nil)
        }
        recoveryRequired = false
        report("Supervisor job \(id.uuidString.lowercased()) \(job.kind.rawValue) \(state.rawValue).")
        return job
    }

    private func ensureAvailable() throws {
        if storageFailed { throw SupervisorJobError.storageUnavailable }
    }

    private func save(_ job: SupervisorJob, recovering: Bool) throws {
        do {
            var pending = job
            pending.state = .running
            pending.reference = nil
            pending.error = nil
            pending.notificationDelivered = nil
            if try Self.exists(name: ".pending", directoryFD: directoryFD) {
                guard recovering, try Self.read(name: ".pending", directoryFD: directoryFD) == pending else {
                    throw SupervisorJobError.invalidRecord
                }
            } else {
                try write(pending, to: ".pending")
            }
            try write(job, to: Self.filename(job.id))
            guard unlinkat(directoryFD, ".pending", 0) == 0 else { throw Self.posixError() }
            guard fsync(directoryFD) == 0 else { throw Self.posixError() }
        } catch {
            storageFailed = true
            throw error
        }
    }

    private func write(_ job: SupervisorJob, to name: String) throws {
        let data = try PropertyListEncoder().encode(job)
        try writeData(data, to: name)
    }

    private func writeData(_ data: Data, to name: String) throws {
        guard data.count <= 16_384 else { throw SupervisorJobError.invalidRecord }
        let temporary = ".\(UUID().uuidString.lowercased()).tmp"
        let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        var openFD = true
        do {
            try data.withUnsafeBytes { bytes in
                var written = 0
                while written < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: written), bytes.count - written)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw count == 0 ? POSIXError(.EIO) : Self.posixError() }
                    written += count
                }
            }
            guard fcntl(fd, F_FULLFSYNC) == 0 else { throw Self.posixError() }
            guard close(fd) == 0 else {
                openFD = false
                throw Self.posixError()
            }
            openFD = false
            guard renameat(directoryFD, temporary, directoryFD, name) == 0 else {
                throw Self.posixError()
            }
            guard fsync(directoryFD) == 0 else { throw Self.posixError() }
        } catch {
            if openFD { close(fd) }
            if unlinkat(directoryFD, temporary, 0) != 0 && errno != ENOENT {
                throw Self.posixError()
            }
            throw error
        }
    }

    private static func exists(name: String, directoryFD: Int32) throws -> Bool {
        var info = stat()
        if fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw posixError()
    }

    private static func read(name: String, directoryFD: Int32) throws -> SupervisorJob {
        try readRecord(SupervisorJob.self, name: name, directoryFD: directoryFD)
    }

    private static func readRecord<T: Decodable>(_ type: T.Type, name: String, directoryFD: Int32) throws -> T {
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 16_384
        else {
            throw SupervisorJobError.invalidRecord
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 16_384 else { throw SupervisorJobError.invalidRecord }
        }
        return try PropertyListDecoder().decode(type, from: data)
    }

    private static func names(directoryFD: Int32) throws -> [String] {
        let duplicate = dup(directoryFD)
        guard duplicate >= 0 else { throw posixError() }
        guard let directory = fdopendir(duplicate) else {
            let error = posixError()
            close(duplicate)
            throw error
        }
        defer { closedir(directory) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw posixError() }
                break
            }
            let capacity = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { result.append(name) }
        }
        return result
    }

    private static func valid(_ job: SupervisorJob) -> Bool {
        guard job.version == 1 else { return false }
        switch job.state {
        case .running:
            return job.reference == nil && job.error == nil && job.notificationDelivered == nil
        case .succeeded:
            return (job.reference?.isEmpty == false || (job.kind == .restore && job.reference == nil))
                && job.error == nil && job.notificationDelivered != false
        case .failed:
            return job.reference == nil && job.error?.isEmpty == false && job.notificationDelivered != false
        }
    }

    private static func filename(_ id: UUID) -> String {
        "\(id.uuidString.lowercased()).plist"
    }

    private static func isTemporaryName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return false }
        let id = String(name.dropFirst().dropLast(4))
        return UUID(uuidString: id)?.uuidString.lowercased() == id
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
