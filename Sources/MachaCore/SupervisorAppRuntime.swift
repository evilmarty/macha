import Darwin
import Foundation

struct SupervisorAppStats: Equatable, Sendable {
    let cpuPercent: Double
    let cpuUsage: UInt64
    let cpuSystemUsage: UInt64
    let onlineCPUs: Int
    let memoryUsage: UInt64
    let memoryLimit: UInt64
    let memoryPercent: Double
    let networkRx: UInt64
    let networkTx: UInt64
    let blkRead: UInt64
    let blkWrite: UInt64

    init(
        cpuPercent: Double,
        cpuUsage: UInt64 = 0,
        cpuSystemUsage: UInt64 = 0,
        onlineCPUs: Int = ProcessInfo.processInfo.processorCount,
        memoryUsage: UInt64,
        memoryLimit: UInt64,
        memoryPercent: Double,
        networkRx: UInt64,
        networkTx: UInt64,
        blkRead: UInt64,
        blkWrite: UInt64
    ) {
        self.cpuPercent = cpuPercent
        self.cpuUsage = cpuUsage
        self.cpuSystemUsage = cpuSystemUsage
        self.onlineCPUs = onlineCPUs
        self.memoryUsage = memoryUsage
        self.memoryLimit = memoryLimit
        self.memoryPercent = memoryPercent
        self.networkRx = networkRx
        self.networkTx = networkTx
        self.blkRead = blkRead
        self.blkWrite = blkWrite
    }

    static let zero = SupervisorAppStats(
        cpuPercent: 0.0,
        memoryUsage: 0,
        memoryLimit: 0,
        memoryPercent: 0.0,
        networkRx: 0,
        networkTx: 0,
        blkRead: 0,
        blkWrite: 0
    )

    var json: [String: Any] {
        json(version: .v1)
    }

    func json(version: SupervisorAPIVersion) -> [String: Any] {
        var result: [String: Any] = [
            "memory_usage": memoryUsage,
            "memory_limit": memoryLimit,
            "memory_percent": memoryPercent,
            "network_rx": networkRx,
            "network_tx": networkTx,
            "blk_read": blkRead,
            "blk_write": blkWrite
        ]
        if version == .v1 {
            result["cpu_percent"] = cpuPercent
        } else {
            result["cpu_usage"] = cpuUsage
            result["cpu_system_usage"] = cpuSystemUsage
            result["online_cpus"] = onlineCPUs
        }
        return result
    }
}

protocol SupervisorAppGuest: Sendable {
    func create() async throws
    func start() async throws
    func wait() async throws -> Int32
    func stop(graceful: Bool) async throws
    func address() async throws -> String
    func stats() async throws -> SupervisorAppStats
    func writeStdin(_ data: Data) async throws
}

extension SupervisorAppGuest {
    func stats() async throws -> SupervisorAppStats { .zero }
    func writeStdin(_ data: Data) async throws { throw SupervisorAppRuntimeError.unavailable }
}

enum SupervisorAppRuntimeError: LocalizedError {
    case unavailable
    case busy
    case alreadyRunning
    case notRunning
    case stdinDisabled
    case cleanup(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "The app runtime is unavailable."
        case .busy: "The app is already changing state."
        case .alreadyRunning: "The app is already running."
        case .notRunning: "The app is not running."
        case .stdinDisabled: "The app does not enable stdin."
        case .cleanup(let message): "App cleanup failed: \(message)"
        }
    }
}

actor SupervisorAppRuntime {
    typealias Launch = @Sendable (SupervisorAppRecord, URL) async throws -> any SupervisorAppGuest
    typealias Resolve = @Sendable (SupervisorAppDefinition) async throws -> String
    typealias Report = @Sendable (String) -> Void
    typealias WatchdogProbe = @Sendable (URL) async -> Bool

    private struct Active {
        let id: UUID
        let guest: any SupervisorAppGuest
        let watcher: Task<Void, Never>
    }

    let registry: SupervisorAppRegistry
    private let data: SupervisorAppData
    private let launch: Launch
    private let resolve: Resolve
    private let report: Report
    private let onAppStarted: (@Sendable (String) async -> Void)?
    private let watchdogProbe: WatchdogProbe
    private let watchdogInterval: Duration
    private let watchdogRestartDelay: Duration
    private let watchdogMaxRetries: Int
    private let watchdogFailureThreshold: Int
    private var active: [String: Active] = [:]
    private var watchdogTasks: [String: Task<Void, Never>] = [:]
    private var watchdogFailures: [String: Int] = [:]
    private var operations: Set<String> = []
    private var pendingExits: [String: (id: UUID, result: Result<Int32, any Error>)] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var accepting = false
    private var suspending = false
    private var cleanupFailure: String?

    init(registry: SupervisorAppRegistry, data: SupervisorAppData,
         launch: @escaping Launch,
         resolve: @escaping Resolve = { _ in throw SupervisorAppRuntimeError.unavailable },
         report: @escaping Report,
         onAppStarted: (@Sendable (String) async -> Void)? = nil,
         watchdogProbe: @escaping WatchdogProbe = SupervisorAppRuntime.defaultWatchdogProbe,
         watchdogInterval: Duration = .seconds(30),
         watchdogRestartDelay: Duration = .seconds(5),
         watchdogMaxRetries: Int = 3,
         watchdogFailureThreshold: Int = 3) {
        self.registry = registry
        self.data = data
        self.launch = launch
        self.resolve = resolve
        self.report = report
        self.onAppStarted = onAppStarted
        self.watchdogProbe = watchdogProbe
        self.watchdogInterval = watchdogInterval
        self.watchdogRestartDelay = watchdogRestartDelay
        self.watchdogMaxRetries = watchdogMaxRetries
        self.watchdogFailureThreshold = watchdogFailureThreshold
    }

    // The Supervisor must hold a durable guest fence before enabling launches.
    func activate() throws {
        guard cleanupFailure == nil, !suspending else { throw SupervisorAppRuntimeError.unavailable }
        accepting = true
    }

    func startAutoBootApps() async {
        guard accepting, cleanupFailure == nil else { return }
        let installed: [SupervisorAppRecord]
        do { installed = try await registry.all() }
        catch {
            report("Unable to read installed apps for auto-boot: \(error.localizedDescription)")
            return
        }
        for record in installed where record.boot == .auto && (record.state == .stopped || record.state == .interrupted) {
            guard accepting, cleanupFailure == nil else { return }
            do {
                try await start(record.slug)
            } catch {
                report("App \(record.slug) auto-boot failed: \(error.localizedDescription)")
            }
        }
    }

    func prepare(_ definition: SupervisorAppDefinition) async throws {
        let label = "App \(definition.slug) install"
        report("\(label) requested.")
        if !definition.degradedCapabilities.isEmpty {
            let list = definition.degradedCapabilities.joined(separator: ", ")
            report("App \(definition.slug) requests unavailable macOS capabilities (\(list)); running without them.")
        }
        var completed = false
        defer { report("\(label) \(completed ? "completed" : "failed").") }
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        let slug = definition.slug
        guard !operations.contains(slug) else { throw SupervisorAppRuntimeError.busy }
        operations.insert(slug)
        defer { finishOperation(slug) }
        guard try await registry.get(slug) == nil else { throw SupervisorAppRegistryError.duplicate }
        let digest = try await resolve(definition)
        try Task.checkCancellation()
        let dynamicIngressPort: UInt16?
        if definition.ingress?.dynamicPort == true {
            var used = Set((try await registry.all()).compactMap { $0.ingress?.port })
            used.formUnion(definition.ports.filter { $0.transport == .tcp }.map(\.guest))
            dynamicIngressPort = SupervisorAppDefinition.allocateIngressPort(excluding: used)
        } else {
            dynamicIngressPort = nil
        }
        try await registry.register(definition.record(imageDigest: digest, dynamicIngressPort: dynamicIngressPort))
        completed = true
    }

    func start(_ slug: String) async throws {
        let label = "App \(Self.logSlug(slug)) start"
        report("\(label) requested.")
        var completed = false
        defer { report("\(label) \(completed ? "completed" : "failed").") }
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        guard !operations.contains(slug) else { throw SupervisorAppRuntimeError.busy }
        guard active[slug] == nil else { throw SupervisorAppRuntimeError.alreadyRunning }
        operations.insert(slug)
        defer { finishOperation(slug) }
        cancelWatchdog(slug, resetFailures: true)
        try await startReserved(slug)
        completed = true
    }

    private func startReserved(_ slug: String) async throws {
        guard let record = try await registry.get(slug) else { throw SupervisorAppRegistryError.notFound }
        guard record.state == .stopped || record.state == .interrupted else {
            throw SupervisorAppRegistryError.invalidTransition
        }
        try await registry.setState(.starting, for: slug)
        var guest: (any SupervisorAppGuest)?
        do {
            let directory = try data.prepare(record)
            let started = try await launch(record, directory)
            guest = started
            try await registry.setState(.running, for: slug)
            let id = UUID()
            let watcher = Task { [weak self] in
                let result: Result<Int32, any Error>
                do { result = .success(try await started.wait()) }
                catch { result = .failure(error) }
                guard !Task.isCancelled else { return }
                await self?.exited(slug, id: id, result: result)
            }
            let instance = Active(id: id, guest: started, watcher: watcher)
            active[slug] = instance
            if record.watchdog, let template = record.watchdogURL {
                startHealthcheck(slug, instance: instance, template: template, ingressPort: record.ingress?.port)
            }
            if let onAppStarted {
                await onAppStarted(slug)
            }
        } catch {
            let original = error
            if let guest {
                do { try await guest.stop(graceful: false) }
                catch { cleanupFailure = error.localizedDescription }
            } else if case SupervisorAppRuntimeError.cleanup(let message) = error {
                cleanupFailure = message
            }
            do { try await registry.setState(.interrupted, for: slug) }
            catch { cleanupFailure = error.localizedDescription }
            if let cleanupFailure {
                throw SupervisorAppRuntimeError.cleanup("\(original.localizedDescription); \(cleanupFailure)")
            }
            throw original
        }
    }

    func configure(_ slug: String, options: Data? = nil, panel: Bool? = nil,
                   boot: SupervisorAppBoot? = nil, autoUpdate: Bool? = nil,
                   watchdog: Bool? = nil, ports: [SupervisorAppPort]? = nil,
                   audioInput: String?? = nil, audioOutput: String?? = nil) async throws {
        let label = "App \(Self.logSlug(slug)) configuration"
        report("\(label) requested.")
        var completed = false
        defer { report("\(label) \(completed ? "completed" : "failed").") }
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        guard !operations.contains(slug) else { throw SupervisorAppRuntimeError.busy }
        operations.insert(slug)
        defer { finishOperation(slug) }
        try await registry.configure(slug, options: options, panel: panel,
                                     boot: boot, autoUpdate: autoUpdate, watchdog: watchdog, ports: ports,
                                     audioInput: audioInput, audioOutput: audioOutput)
        if let watchdog {
            if watchdog {
                if let instance = active[slug], watchdogTasks[slug] == nil,
                   let record = try await registry.get(slug),
                   let template = record.watchdogURL {
                    startHealthcheck(slug, instance: instance, template: template, ingressPort: record.ingress?.port)
                }
            } else {
                cancelWatchdog(slug, resetFailures: true)
            }
        }
        completed = true
    }

    func setProtected(_ protected: Bool, for slug: String) async throws {
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        guard !operations.contains(slug) else { throw SupervisorAppRuntimeError.busy }
        operations.insert(slug)
        defer { finishOperation(slug) }
        try await registry.setProtected(protected, for: slug)
    }

    func setSystemOptions(systemManaged: Bool, configEntry: String?, for slug: String) async throws {
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        guard !operations.contains(slug) else { throw SupervisorAppRuntimeError.busy }
        operations.insert(slug)
        defer { finishOperation(slug) }
        try await registry.setSystemOptions(systemManaged: systemManaged, configEntry: configEntry, for: slug)
    }

    func update(_ definition: SupervisorAppDefinition) async throws {
        try await replaceDefinition(definition, labelVerb: "update")
    }

    func rebuild(_ definition: SupervisorAppDefinition) async throws {
        try await replaceDefinition(definition.rebuilding(), labelVerb: "rebuild")
    }

    private func replaceDefinition(_ definition: SupervisorAppDefinition, labelVerb: String) async throws {
        let slug = definition.slug
        let label = "App \(slug) \(labelVerb)"
        report("\(label) requested.")
        if !definition.degradedCapabilities.isEmpty {
            let list = definition.degradedCapabilities.joined(separator: ", ")
            report("App \(slug) requests unavailable macOS capabilities (\(list)); running without them.")
        }
        var completed = false
        defer { report("\(label) \(completed ? "completed" : "failed").") }
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        guard !operations.contains(slug) else { throw SupervisorAppRuntimeError.busy }
        operations.insert(slug)
        defer { finishOperation(slug) }
        guard let original = try await registry.get(slug) else { throw SupervisorAppRegistryError.notFound }
        let digest = try await resolve(definition)
        try Task.checkCancellation()
        cancelWatchdog(slug, resetFailures: true)
        let wasRunning = active[slug] != nil
        if wasRunning { try await stopReserved(slug, graceful: true) }
        guard let current = try await registry.get(slug) else { throw SupervisorAppRegistryError.notFound }
        var newIngress = definition.ingress
        if let ingress = newIngress, ingress.dynamicPort {
            var used = Set((try await registry.all()).filter { $0.slug != slug }.compactMap { $0.ingress?.port })
            used.formUnion(definition.ports.filter { $0.transport == .tcp }.map(\.guest))
            let preferred = original.ingress?.dynamicPort == true ? original.ingress?.port : nil
            let allocated = SupervisorAppDefinition.allocateIngressPort(excluding: used, preferred: preferred)
            newIngress = SupervisorAppIngress(port: allocated, entry: ingress.entry, admin: ingress.admin,
                                              title: ingress.title, icon: ingress.icon,
                                              stream: ingress.stream ?? false, dynamicPort: true,
                                              panel: ingress.panel)
        }
        if original.ingress?.panel == true { newIngress?.panel = true }
        let preservedBoot: SupervisorAppBoot = definition.bootConfig == .manualOnly ? .manual : original.boot
        let replacement = SupervisorAppRecord(
            slug: slug, image: definition.image, imageDigest: digest, version: definition.version,
            options: original.options, optionsSchema: definition.optionsSchema,
            supervisorAPI: definition.supervisorAPI, supervisorRole: definition.supervisorRole,
            homeAssistantAPI: definition.homeAssistantAPI, authAPI: definition.authAPI ? true : nil,
            services: definition.services.isEmpty ? nil : definition.services,
            discovery: definition.discovery.isEmpty ? nil : definition.discovery,
            environment: definition.environment,
            ports: definition.ports, ingress: newIngress, useInit: definition.useInit,
            tmpfs: definition.tmpfs, stdin: definition.stdin,
            ulimits: definition.ulimits, journald: definition.journald,
            realtime: definition.realtime ? true : nil,
            uart: definition.uart ? true : nil,
            audio: definition.audio ? true : nil,
            audioInput: definition.audio ? original.audioInput : nil,
            audioOutput: definition.audio ? original.audioOutput : nil,
            mappings: definition.mappings,
            boot: preservedBoot,
            bootConfig: definition.bootConfig,
            autoUpdate: original.autoUpdate,
            watchdog: original.watchdog,
            watchdogURL: definition.watchdogURL,
            protected: original.protected,
            systemManaged: original.systemManaged,
            systemManagedConfigEntry: original.systemManagedConfigEntry,
            state: current.state
        )
        try await registry.replace(replacement)
        if wasRunning { try await startReserved(slug) }
        completed = true
    }

    func remove(_ slug: String, removeData: Bool = false) async throws {
        let label = "App \(Self.logSlug(slug)) removal"
        report("\(label) requested.")
        var completed = false
        defer { report("\(label) \(completed ? "completed" : "failed").") }
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        guard !operations.contains(slug) else { throw SupervisorAppRuntimeError.busy }
        operations.insert(slug)
        defer { finishOperation(slug) }
        guard try await registry.get(slug) != nil else { throw SupervisorAppRegistryError.notFound }
        cancelWatchdog(slug, resetFailures: true)
        if active[slug] != nil { try await stopReserved(slug, graceful: true) }
        if removeData { try data.remove(slug) }
        try await registry.unregister(slug)
        completed = true
    }

    func restart(_ slug: String) async throws {
        let label = "App \(Self.logSlug(slug)) restart"
        report("\(label) requested.")
        var completed = false
        defer { report("\(label) \(completed ? "completed" : "failed").") }
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        guard !operations.contains(slug) else { throw SupervisorAppRuntimeError.busy }
        operations.insert(slug)
        defer { finishOperation(slug) }
        cancelWatchdog(slug, resetFailures: true)
        if active[slug] != nil { try await stopReserved(slug, graceful: true) }
        try await startReserved(slug)
        completed = true
    }

    func stop(_ slug: String) async throws {
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        cancelWatchdog(slug, resetFailures: true)
        try await stopActive(slug, graceful: true)
    }

    func address(_ slug: String) async throws -> String {
        guard let instance = active[slug], !operations.contains(slug) else {
            throw SupervisorAppRuntimeError.notRunning
        }
        return try await instance.guest.address()
    }

    func stats(_ slug: String) async throws -> SupervisorAppStats {
        guard try await registry.get(slug) != nil else { throw SupervisorAppRegistryError.notFound }
        guard let instance = active[slug], !operations.contains(slug) else {
            return .zero
        }
        return try await instance.guest.stats()
    }

    func writeStdin(_ data: Data, to slug: String) async throws {
        guard accepting, cleanupFailure == nil else { throw SupervisorAppRuntimeError.unavailable }
        guard let record = try await registry.get(slug) else { throw SupervisorAppRegistryError.notFound }
        guard record.stdin else { throw SupervisorAppRuntimeError.stdinDisabled }
        guard let instance = active[slug], !operations.contains(slug) else {
            throw SupervisorAppRuntimeError.notRunning
        }
        try await instance.guest.writeStdin(data)
    }

    // Reject new starts and wait for in-flight transitions before stopping guests.
    func suspend() async throws {
        guard !suspending else { throw SupervisorAppRuntimeError.busy }
        suspending = true
        defer { suspending = false }
        accepting = false
        for slug in Array(watchdogTasks.keys) {
            cancelWatchdog(slug, resetFailures: true)
        }
        if !operations.isEmpty {
            await withCheckedContinuation { waiters.append($0) }
        }
        var failures: [String] = []
        for slug in active.keys.sorted() {
            do { try await stopActive(slug, graceful: true) }
            catch { failures.append("\(slug): \(error.localizedDescription)") }
        }
        if let cleanupFailure { failures.append(cleanupFailure) }
        if !failures.isEmpty { throw SupervisorAppRuntimeError.cleanup(failures.joined(separator: "; ")) }
    }

    private func stopActive(_ slug: String, graceful: Bool) async throws {
        guard !operations.contains(slug) else { throw SupervisorAppRuntimeError.busy }
        operations.insert(slug)
        defer { finishOperation(slug) }
        try await stopReserved(slug, graceful: graceful)
    }

    private func stopReserved(_ slug: String, graceful: Bool) async throws {
        let label = "App \(Self.logSlug(slug)) stop"
        report("\(label) requested.")
        var completed = false
        defer { report("\(label) \(completed ? "completed" : "failed").") }
        guard let instance = active[slug] else { throw SupervisorAppRuntimeError.notRunning }
        instance.watcher.cancel()
        var failures: [String] = []
        do { try await registry.setState(.stopping, for: slug) }
        catch { failures.append(error.localizedDescription) }
        do {
            try await instance.guest.stop(graceful: graceful)
            active.removeValue(forKey: slug)
        } catch {
            failures.append(error.localizedDescription)
        }
        if failures.isEmpty {
            do { try await registry.setState(.stopped, for: slug) }
            catch { failures.append(error.localizedDescription) }
        } else {
            do { try await registry.setState(.interrupted, for: slug) }
            catch { failures.append(error.localizedDescription) }
        }
        if !failures.isEmpty {
            cleanupFailure = failures.joined(separator: "; ")
            throw SupervisorAppRuntimeError.cleanup(cleanupFailure!)
        }
        completed = true
    }

    private func exited(_ slug: String, id: UUID, result: Result<Int32, any Error>) async {
        guard let instance = active[slug], instance.id == id else { return }
        if operations.contains(slug) {
            pendingExits[slug] = (id, result)
            return
        }
        operations.insert(slug)
        defer { finishOperation(slug) }
        cancelWatchdog(slug, resetFailures: false)
        let reason: String
        switch result {
        case .success(let status): reason = "exited with status \(status)"
        case .failure: reason = "monitoring failed"
        }
        var failures: [String] = []
        do {
            try await instance.guest.stop(graceful: false)
            active.removeValue(forKey: slug)
        } catch { failures.append(error.localizedDescription) }
        do { try await registry.setState(.interrupted, for: slug) }
        catch { failures.append(error.localizedDescription) }
        if !failures.isEmpty { cleanupFailure = failures.joined(separator: "; ") }
        report("App \(slug) \(reason)." + (failures.isEmpty ? "" : " Cleanup failed."))
        if failures.isEmpty, accepting, !suspending, cleanupFailure == nil,
           let record = try? await registry.get(slug), record.watchdog {
            scheduleWatchdogExitRestart(slug)
        }
    }

    private func cancelWatchdog(_ slug: String, resetFailures: Bool) {
        watchdogTasks.removeValue(forKey: slug)?.cancel()
        if resetFailures { watchdogFailures.removeValue(forKey: slug) }
    }

    private func scheduleWatchdogExitRestart(_ slug: String) {
        let attempt = (watchdogFailures[slug] ?? 0) + 1
        guard attempt <= watchdogMaxRetries else {
            report("App \(slug) watchdog stopped restarting after \(watchdogMaxRetries) attempts.")
            return
        }
        watchdogFailures[slug] = attempt
        report("App \(slug) watchdog scheduling restart (attempt \(attempt)/\(watchdogMaxRetries)).")
        let delay = watchdogRestartDelay
        watchdogTasks[slug]?.cancel()
        watchdogTasks[slug] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.watchdogRestartAfterExit(slug)
        }
    }

    private func watchdogRestartAfterExit(_ slug: String) async {
        watchdogTasks.removeValue(forKey: slug)
        guard accepting, !suspending, cleanupFailure == nil else { return }
        guard active[slug] == nil, !operations.contains(slug) else { return }
        guard let record = try? await registry.get(slug), record.watchdog else { return }
        operations.insert(slug)
        defer { finishOperation(slug) }
        do {
            try await startReserved(slug)
            report("App \(slug) watchdog restart completed.")
        } catch {
            report("App \(slug) watchdog restart failed: \(error.localizedDescription)")
            if accepting, !suspending, cleanupFailure == nil,
               let latest = try? await registry.get(slug), latest.watchdog {
                scheduleWatchdogExitRestart(slug)
            }
        }
    }

    private func startHealthcheck(_ slug: String, instance: Active, template: String, ingressPort: UInt16?) {
        watchdogTasks[slug]?.cancel()
        let interval = watchdogInterval
        let threshold = watchdogFailureThreshold
        let probe = watchdogProbe
        let expectedID = instance.id
        let guest = instance.guest
        watchdogTasks[slug] = Task { [weak self] in
            var consecutiveFailures = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                guard await self.isActiveWatchdogTarget(slug, id: expectedID) else { return }
                let healthy: Bool
                if let host = try? await guest.address(),
                   let url = SupervisorAppWatchdog.resolvedURL(template: template, host: host, ingressPort: ingressPort) {
                    healthy = await probe(url)
                } else {
                    healthy = false
                }
                guard !Task.isCancelled else { return }
                if healthy {
                    consecutiveFailures = 0
                    await self.resetWatchdogFailures(slug)
                } else {
                    consecutiveFailures += 1
                    if consecutiveFailures >= threshold {
                        await self.watchdogRestartUnhealthy(slug, expectedID: expectedID)
                        return
                    }
                }
            }
        }
    }

    private func isActiveWatchdogTarget(_ slug: String, id: UUID) async -> Bool {
        guard accepting, !suspending, cleanupFailure == nil else { return false }
        guard active[slug]?.id == id else { return false }
        guard let record = try? await registry.get(slug), record.watchdog else { return false }
        return true
    }

    private func resetWatchdogFailures(_ slug: String) {
        watchdogFailures.removeValue(forKey: slug)
    }

    private func watchdogRestartUnhealthy(_ slug: String, expectedID: UUID) async {
        watchdogTasks.removeValue(forKey: slug)
        guard accepting, !suspending, cleanupFailure == nil else { return }
        guard active[slug]?.id == expectedID, !operations.contains(slug) else { return }
        guard let record = try? await registry.get(slug), record.watchdog else { return }
        let attempt = (watchdogFailures[slug] ?? 0) + 1
        guard attempt <= watchdogMaxRetries else {
            report("App \(slug) watchdog healthcheck stopped restarting after \(watchdogMaxRetries) attempts.")
            return
        }
        watchdogFailures[slug] = attempt
        report("App \(slug) watchdog healthcheck failed; restarting (attempt \(attempt)/\(watchdogMaxRetries)).")
        operations.insert(slug)
        defer { finishOperation(slug) }
        do {
            if active[slug]?.id == expectedID {
                try await stopReserved(slug, graceful: true)
            }
            try await startReserved(slug)
        } catch {
            report("App \(slug) watchdog healthcheck restart failed: \(error.localizedDescription)")
        }
    }

    static func defaultWatchdogProbe(_ url: URL) async -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        switch scheme {
        case "http", "https":
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 5
            config.timeoutIntervalForResource = 5
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            do {
                let (_, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return false }
                return (200..<500).contains(http.statusCode)
            } catch {
                return false
            }
        case "tcp":
            guard let host = url.host, let port = url.port, (1...65535).contains(port) else { return false }
            return await Task.detached(priority: .utility) {
                Self.probeTCP(host: host, port: port, timeoutMilliseconds: 5000)
            }.value
        default:
            return false
        }
    }

    private static func probeTCP(host: String, port: Int, timeoutMilliseconds: Int32) -> Bool {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else { return false }
        defer { freeaddrinfo(first) }
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                defer { close(fd) }
                let flags = fcntl(fd, F_GETFL, 0)
                if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
                let rc = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if rc == 0 { return true }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&pfd, 1, timeoutMilliseconds) > 0 {
                        var err: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0, err == 0 {
                            return true
                        }
                    }
                }
            }
            current = info.pointee.ai_next
        }
        return false
    }

    private func finishOperation(_ slug: String) {
        operations.remove(slug)
        if let pending = pendingExits.removeValue(forKey: slug) {
            Task { await self.exited(slug, id: pending.id, result: pending.result) }
        }
        if operations.isEmpty {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private static func logSlug(_ slug: String) -> String {
        SupervisorAppRecord.validSlug(slug) ? slug : "<invalid>"
    }
}
