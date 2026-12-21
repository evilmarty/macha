import Foundation

public enum CoreState: Equatable, Sendable {
    case stopped
    case starting(String)
    case downloading(String, Double)
    case running([String])
    case stopping
    case failed(String)
}

public enum CoreBackupActivity: Equatable, Sendable {
    case backingUp(Double?)
    case restoring(Double?)
}

private struct ShutdownTimeout: LocalizedError {
    var errorDescription: String? { "Core did not stop within 30 seconds." }
}

private final class ShutdownGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

private final class DownloadProgressFilter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastProgress: (message: String, percent: Int)?

    func shouldForward(_ event: RuntimeEvent) -> Bool {
        lock.withLock {
            guard case .downloadProgress(let message, let progress) = event else {
                lastProgress = nil
                return true
            }
            guard progress.isFinite else { return true }
            let percent = Int((min(max(progress, 0), 1) * 100).rounded(.down))
            if let lastProgress, lastProgress.message == message, lastProgress.percent == percent {
                return false
            }
            lastProgress = (message, percent)
            return true
        }
    }
}

@MainActor
public final class Supervisor {
    public private(set) var state: CoreState = .stopped {
        didSet {
            if case .running = state { lastRunningState = state }
            if case .stopped = state {
                coreRestartRequired = false
                coreBackupActivity = nil
                bluetoothProxyStatus = .stopped
            }
            if case .failed = state {
                coreRestartRequired = false
                coreBackupActivity = nil
                bluetoothProxyStatus = .stopped
            }
            if oldValue != state {
                if case .downloading(let oldDetail, _) = oldValue,
                    case .downloading(let detail, _) = state, oldDetail == detail
                {
                    // Progress within a download is not a new lifecycle event.
                } else {
                    recordState()
                }
            }
            onChange?(state)
        }
    }
    public private(set) var installedApps: [InstalledApp] = [] {
        didSet {
            if oldValue != installedApps {
                onAppsChange?(installedApps)
            }
        }
    }
    public private(set) var coreUpdateVersion: String? {
        didSet {
            if oldValue != coreUpdateVersion {
                onCoreUpdateChange?(coreUpdateVersion)
            }
        }
    }
    public private(set) var machaUpdateRelease: MachaReleaseInfo? {
        didSet {
            if oldValue != machaUpdateRelease {
                onMachaUpdateChange?(machaUpdateRelease)
            }
        }
    }
    public private(set) var coreRestartRequired = false {
        didSet {
            if oldValue != coreRestartRequired {
                onCoreRestartRequiredChange?(coreRestartRequired)
            }
        }
    }
    public private(set) var coreBackupActivity: CoreBackupActivity? {
        didSet {
            if oldValue != coreBackupActivity {
                onCoreBackupActivityChange?(coreBackupActivity)
            }
        }
    }
    public private(set) var activeProgress: [Double] = [] {
        didSet {
            if oldValue != activeProgress {
                onProgressChange?(activeProgress)
            }
        }
    }
    public private(set) var bluetoothProxyStatus: BluetoothProxyStatus = .stopped {
        didSet {
            if oldValue != bluetoothProxyStatus {
                onBluetoothProxyStatusChange?(bluetoothProxyStatus)
            }
        }
    }
    public var onChange: (@MainActor (CoreState) -> Void)?
    public var onAppsChange: (@MainActor ([InstalledApp]) -> Void)?
    public var onCoreUpdateChange: (@MainActor (String?) -> Void)?
    public var onMachaUpdateChange: (@MainActor (MachaReleaseInfo?) -> Void)?
    public var onCoreRestartRequiredChange: (@MainActor (Bool) -> Void)?
    public var onCoreBackupActivityChange: (@MainActor (CoreBackupActivity?) -> Void)?
    public var onProgressChange: (@MainActor ([Double]) -> Void)?
    public var onBluetoothProxyStatusChange: (@MainActor (BluetoothProxyStatus) -> Void)?
    public var onDiscoveryWarning: (@MainActor (String) -> Void)?
    public var onActionError: (@MainActor (String) -> Void)?
    public var onAppActionError: (@MainActor (String) -> Void)?
    private let runtime: any SupervisorRuntime
    private let log: SupervisorLog?
    private var lastRunningState: CoreState?
    private var operation: Task<Void, Never>?
    private var generation = UUID()
    private var quitting = false
    private var operationFailure: Error?
    private let shutdownTimeout: Duration

    public init(runtime: any SupervisorRuntime, log: SupervisorLog? = nil) {
        self.runtime = runtime
        self.log = log
        shutdownTimeout = .seconds(30)
    }

    init(runtime: any SupervisorRuntime, shutdownTimeout: Duration) {
        self.runtime = runtime
        self.log = nil
        self.shutdownTimeout = shutdownTimeout
    }

    private func record(_ message: String) {
        do {
            try log?.record(message)
        } catch {
            UnifiedLogging.supervisor.error(
                "unable to write Supervisor log: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func recordState() {
        switch state {
        case .stopped: record("Core stopped")
        case .starting(let detail): record("Core starting: \(detail)")
        case .downloading(let detail, _): record("Core downloading: \(detail)")
        case .running: record("Core running")
        case .stopping: record("Core stopping")
        case .failed(let detail): record("Core failed: \(detail)")
        }
    }

    public func start() {
        guard !quitting, operation == nil else { return }
        switch state {
        case .stopped, .failed: break
        default: return
        }
        state = .starting("Preparing Core")
        operationFailure = nil
        operation = Task {
            await performStart()
            operation = nil
        }
    }

    public func refreshInstalledApps() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.installedApps = await self.runtime.installedApps()
        }
    }

    public func startApp(_ slug: String) {
        guard !quitting else { return }
        Task {
            do {
                try await runtime.startApp(slug)
            } catch {
                onAppActionError?(error.localizedDescription)
            }
        }
    }

    public func updateApp(_ slug: String) {
        guard !quitting else { return }
        Task {
            do {
                try await runtime.updateApp(slug)
            } catch {
                onAppActionError?(error.localizedDescription)
            }
        }
    }

    public func updateCore() {
        guard !quitting else { return }
        Task {
            do {
                try await runtime.updateCore()
            } catch {
                onActionError?(error.localizedDescription)
            }
        }
    }

    public func checkForMachaUpdate() async throws -> MachaUpdateCheckResult {
        let result = try await runtime.checkForMachaUpdate()
        machaUpdateRelease = result.updateAvailable ? result.latestRelease : nil
        return result
    }

    public func updateMacha() async throws {
        guard !quitting else { return }
        try await runtime.updateMacha(version: nil)
    }

    public func stopApp(_ slug: String) {
        guard !quitting else { return }
        Task {
            do {
                try await runtime.stopApp(slug)
            } catch {
                onAppActionError?(error.localizedDescription)
            }
        }
    }

    public func restartApp(_ slug: String) {
        guard !quitting else { return }
        Task {
            do {
                try await runtime.restartApp(slug)
            } catch {
                onAppActionError?(error.localizedDescription)
            }
        }
    }

    public func stop() {
        guard !quitting, operation == nil, case .running = state else { return }
        let previous = state
        state = .stopping
        operation = Task {
            do {
                try await runtime.stop()
                installedApps = await runtime.installedApps()
                activeProgress = []
                state = .stopped
            } catch {
                if quitting {
                    operationFailure = error
                } else if error is SupervisorLifecycleError {
                    if case .stopping = state { state = previous }
                    onActionError?(error.localizedDescription)
                } else {
                    activeProgress = []
                    state = .failed(error.localizedDescription)
                }
            }
            operation = nil
        }
    }

    public func restart() {
        guard !quitting, operation == nil, case .running = state else { return }
        let previous = state
        state = .stopping
        operation = Task {
            do {
                try await runtime.stop()
                try Task.checkCancellation()
                state = .starting("Preparing Core")
                await performStart()
            } catch {
                if quitting, !(error is CancellationError) {
                    operationFailure = error
                } else if !quitting, error is SupervisorLifecycleError {
                    if case .stopping = state { state = previous }
                    onActionError?(error.localizedDescription)
                } else if !quitting {
                    state = .failed(error.localizedDescription)
                }
            }
            operation = nil
        }
    }

    public func shutdown() async throws {
        let previousState = state
        let previousGeneration = generation
        quitting = true
        let deadline = ContinuousClock.now.advanced(by: shutdownTimeout)
        do {
            operation?.cancel()
            if let operation {
                let waiting = Task<Void, Error> { await operation.value }
                try await waitForShutdown(waiting, until: deadline)
            }
            generation = UUID()
            state = .stopping
            let stopping = Task { try await runtime.stop() }
            try await waitForShutdown(stopping, until: deadline)
            if let operationFailure { throw operationFailure }
            activeProgress = []
            state = .stopped
        } catch {
            quitting = false
            if error is SupervisorLifecycleError,
                let running =
                    if case .running = previousState { previousState } else if case .stopping = previousState {
                        lastRunningState
                    } else { nil }
            {
                generation = previousGeneration
                state = running
            } else {
                generation = UUID()
                state = .failed(error.localizedDescription)
            }
            throw error
        }
    }

    private func waitForShutdown(_ task: Task<Void, Error>, until deadline: ContinuousClock.Instant) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = ShutdownGate(continuation)
            Task {
                do {
                    try await task.value
                    gate.finish(.success(()))
                } catch { gate.finish(.failure(error)) }
            }
            Task {
                try? await Task.sleep(until: deadline, clock: .continuous)
                gate.finish(.failure(ShutdownTimeout()))
            }
        }
    }

    private func performStart() async {
        let current = UUID()
        generation = current
        let progressFilter = DownloadProgressFilter()
        do {
            let addresses = try await runtime.start { [weak self] event in
                guard progressFilter.shouldForward(event) else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.generation == current, !self.quitting else { return }
                    switch event {
                    case .progress(let message):
                        switch self.state {
                        case .starting, .downloading, .running: self.state = .starting(message)
                        default: break
                        }
                    case .downloadProgress(let message, let progress):
                        switch self.state {
                        case .starting, .downloading, .running: self.state = .downloading(message, progress)
                        default: break
                        }
                    case .endpoints(let addresses):
                        switch self.state {
                        case .starting, .downloading, .running: self.state = .running(addresses)
                        default: break
                        }
                    case .installedApps(let apps):
                        self.installedApps = apps
                    case .coreUpdateAvailable(let version):
                        self.coreUpdateVersion = version
                    case .machaUpdateAvailable(let release):
                        self.machaUpdateRelease = release
                    case .coreRestartRequired(let required):
                        self.coreRestartRequired = required
                    case .coreBackupActivity(let activity):
                        self.coreBackupActivity = activity
                    case .operationProgress(let progress):
                        self.activeProgress = progress
                    case .failed(let message):
                        self.generation = UUID()
                        self.activeProgress = []
                        self.state = .failed(message)
                    case .discoveryWarning(let message):
                        self.record("Discovery warning: \(message)")
                        self.onDiscoveryWarning?(message)
                    case .bluetoothProxyStatus(let status):
                        self.bluetoothProxyStatus = status
                    }
                }
            }
            guard generation == current, !quitting else { return }
            state = .running(addresses)
        } catch {
            if quitting, !(error is CancellationError) {
                operationFailure = error
            }
            guard generation == current, !quitting else { return }
            activeProgress = []
            state = .failed(error.localizedDescription)
        }
    }
}
