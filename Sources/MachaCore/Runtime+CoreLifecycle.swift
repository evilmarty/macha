import Containerization
import ContainerizationExtras
import Darwin
import Foundation

extension MachaRuntime {
    func currentCore() throws -> LinuxContainer {
        guard let instance = active, instance.started else { throw RuntimeError.exitedDuringStartup }
        return instance.container
    }

    func refreshCoreUpdates() async {
        let channel = await currentSupervisorChannel()
        _ = await coreUpdateChecker.refreshBestEffort(channel: channel)
        await emitCoreUpdateAvailability()
    }

    func refreshMachaUpdates() async {
        let channel = await currentSupervisorChannel()
        _ = await machaUpdateChecker.refreshBestEffort(channel: channel)
        await emitMachaUpdateAvailability()
    }

    func emitMachaUpdateAvailability() async {
        let current = MachaVersion.currentAppVersion()
        if let release = await machaUpdateChecker.currentLatestRelease(),
            MachaVersion.isNewer(release.version, than: current)
        {
            reportEvent?(.machaUpdateAvailable(release))
        } else {
            reportEvent?(.machaUpdateAvailable(nil))
        }
    }

    public func checkForMachaUpdate() async throws -> MachaUpdateCheckResult {
        let channel = await currentSupervisorChannel()
        let latest = try await machaUpdateChecker.refresh(channel: channel)
        await emitMachaUpdateAvailability()
        return MachaUpdateCheckResult(currentVersion: MachaVersion.currentAppVersion(), latestRelease: latest)
    }

    public func updateMacha(version requestedVersion: String? = nil) async throws {
        let staged = try await stageMachaUpdate(version: requestedVersion)
        do {
            try await applyStagedMachaUpdate(staged)
        } catch {
            staged.cleanup()
            throw error
        }
    }

    func performSupervisorUpdateFromAPI(version requestedVersion: String?) async throws {
        let staged = try await stageMachaUpdate(version: requestedVersion)
        Task { [weak self] in
            // Allow the HTTP 200 response to flush before stopping Core and exiting.
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else {
                staged.cleanup()
                return
            }
            do {
                try await self.applyStagedMachaUpdate(staged)
            } catch {
                staged.cleanup()
                await self.recordSupervisorUpdateFailure(error)
            }
        }
    }

    private func stageMachaUpdate(version requestedVersion: String?) async throws -> StagedMachaUpdate {
        if let session = supervisorSession {
            let permit: UUID
            do {
                permit = try await session.jobs.beginLifecycleChange()
            } catch SupervisorJobError.busy {
                throw SupervisorLifecycleError.busy
            } catch SupervisorJobError.recoveryRequired {
                throw SupervisorLifecycleError.recoveryRequired
            }
            try? await session.jobs.endLifecycleChange(permit)
        }

        _ = try await machaUpdater.validateInstallLocation()

        let channel = await currentSupervisorChannel()
        let release: MachaReleaseInfo
        if let cached = await machaUpdateChecker.currentLatestRelease() {
            release = cached
        } else {
            release = try await machaUpdateChecker.refresh(channel: channel)
        }

        let current = MachaVersion.currentAppVersion()
        if let requestedVersion {
            guard let reqParsed = MachaVersion(requestedVersion),
                let latestParsed = MachaVersion(release.version),
                reqParsed == latestParsed
            else {
                throw MachaUpdateError.versionMismatch(requested: requestedVersion, latest: release.version)
            }
        }
        guard MachaVersion.isNewer(release.version, than: current) else {
            throw MachaUpdateError.noUpdateAvailable(current)
        }

        do { try supervisorLog.record("Downloading macHA \(release.version) update") } catch {
            UnifiedLogging.supervisor.error("unable to write macHA update log")
        }

        let report = reportEvent
        defer { report?(.operationProgress([])) }
        let staged = try await machaUpdater.stageUpdate(for: release) { fraction in
            report?(.operationProgress([fraction]))
        }
        return staged
    }

    private func applyStagedMachaUpdate(_ staged: StagedMachaUpdate) async throws {
        do { try supervisorLog.record("Installing macHA \(staged.release.version) update and relaunching") } catch {
            UnifiedLogging.supervisor.error("unable to write macHA update install log")
        }
        try await stop()
        try MachaUpdater.scheduleInstallAndRelaunch(staged)
        Darwin.exit(0)
    }

    private func recordSupervisorUpdateFailure(_ error: Error) {
        do { try supervisorLog.record("macHA update failed: \(error.localizedDescription)") } catch {
            UnifiedLogging.supervisor.error("unable to write macHA update failure log")
        }
        reportEvent?(.failed(error.localizedDescription))
    }

    private func currentSupervisorChannel() async -> String {
        if let session = supervisorSession {
            return await session.status.currentChannel
        }
        return (try? SupervisorSetup.readOptions(directory: directory).channel) ?? "stable"
    }

    func emitCoreUpdateAvailability() async {
        let latest = await coreUpdateChecker.currentLatestVersion()
        let available: String? =
            if let latest, CoreVersion.isNewer(latest, than: installedCoreVersion) {
                latest
            } else {
                nil
            }
        reportEvent?(.coreUpdateAvailable(available))
    }

    func restartRunningCore(safeMode: Bool = false) async throws {
        guard let session = supervisorSession, let report = reportEvent,
            active != nil, launchID != nil, !isStarting, cleanupTask == nil
        else {
            throw RuntimeError.exitedDuringStartup
        }
        let permit = try await session.jobs.beginLifecycleChange()
        var stopped = false
        do {
            guard active != nil, launchID != nil, !isStarting else { throw RuntimeError.exitedDuringStartup }
            try SupervisorRestoreJournal.requireClearForStartup(directory: directory, completingRestore: nil)
            report(.progress("Restarting Core"))
            stopped = true
            try await stopActive(graceful: true)
            launchID = nil
            if safeMode {
                try Self.createSafeModeMarker(in: directory)
            }
            let endpoints = try await startSupervised(
                report: report, decision: .ready,
                completingRestore: nil, existingPermit: permit)
            try await session.jobs.endLifecycleChange(permit)
            report(.endpoints(endpoints))
        } catch {
            let original = error
            UnifiedLogging.supervisor.error("Core restart failed: \(original.localizedDescription, privacy: .public)")
            do { try await session.jobs.endLifecycleChange(permit) } catch {
                throw RuntimeError.cleanup("\(original.localizedDescription) Lifecycle permit cleanup failed.")
            }
            if stopped { report(.failed("Core restart failed. Open Logs for details.")) }
            throw original
        }
    }

    struct StartupCoreResolution: Equatable, Sendable {
        let version: String
        let reference: String
        let reuseExistingReference: String?
    }

    static func readConfiguredCoreVersion(in directory: URL) -> String? {
        let versionFile =
            directory
            .appendingPathComponent("config", isDirectory: true)
            .appendingPathComponent(".HA_VERSION")
        guard let contents = try? String(contentsOf: versionFile, encoding: .utf8) else {
            return nil
        }
        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = CoreVersion(trimmed), parsed.isSupported else {
            return nil
        }
        return parsed.rawValue
    }

    static func coreVersion(fromLabels labels: [String: String]?) -> String? {
        guard let labels else { return nil }
        for key in ["io.hass.version", "org.opencontainers.image.version"] {
            if let raw = labels[key], let parsed = CoreVersion(raw), parsed.isSupported {
                return parsed.rawValue
            }
        }
        return nil
    }

    static func resolveStartupCore(
        savedVersion: String?,
        repository: String = CoreUpdateChecker.defaultImageRepository,
        hasExistingLegacyImage: Bool,
        existingLegacyImageVersion: String?,
        configuredVersion: String?,
        fetchLatestVersion: () async -> String?
    ) async -> StartupCoreResolution {
        if let savedVersion, CoreVersion.isSupported(savedVersion) {
            return StartupCoreResolution(
                version: savedVersion,
                reference: CoreUpdateChecker.imageReference(for: savedVersion, repository: repository),
                reuseExistingReference: nil
            )
        }
        if hasExistingLegacyImage {
            let version =
                existingLegacyImageVersion
                ?? configuredVersion
                ?? CoreVersion.minimumSupportedString
            return StartupCoreResolution(
                version: version,
                reference: CoreUpdateChecker.imageReference(for: version, repository: repository),
                reuseExistingReference: CoreUpdateChecker.imageReference(for: "stable", repository: repository)
            )
        }
        if let configuredVersion, CoreVersion.isSupported(configuredVersion) {
            return StartupCoreResolution(
                version: configuredVersion,
                reference: CoreUpdateChecker.imageReference(for: configuredVersion, repository: repository),
                reuseExistingReference: nil
            )
        }
        if let latest = await fetchLatestVersion(), CoreVersion.isSupported(latest) {
            return StartupCoreResolution(
                version: latest,
                reference: CoreUpdateChecker.imageReference(for: latest, repository: repository),
                reuseExistingReference: nil
            )
        }
        return StartupCoreResolution(
            version: CoreVersion.minimumSupportedString,
            reference: CoreUpdateChecker.imageReference(for: "stable", repository: repository),
            reuseExistingReference: nil
        )
    }

    static func resolveCoreUpdateTarget(
        requestedVersion: String?,
        installedVersion: String,
        latestVersion: String?
    ) throws -> String {
        let rawTarget: String
        if let requestedVersion {
            let trimmed = requestedVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw SupervisorCoreControlError.unsupported("Invalid Home Assistant Core version")
            }
            rawTarget = trimmed
        } else if let latestVersion, !latestVersion.isEmpty {
            rawTarget = latestVersion
        } else {
            throw SupervisorCoreControlError.unsupported("Unable to determine the latest Home Assistant Core version")
        }
        guard CoreVersion.isSupported(rawTarget) else {
            throw SupervisorCoreControlError.unsupported(
                "Home Assistant Core \(rawTarget) is below the minimum supported version \(CoreVersion.minimumSupportedString)"
            )
        }
        guard rawTarget != installedVersion else {
            throw SupervisorCoreControlError.unsupported("Home Assistant Core is already on version \(rawTarget)")
        }
        return rawTarget
    }

    public func updateCore(version requestedVersion: String? = nil, backup: Bool = false) async throws {
        guard let session = supervisorSession, let report = reportEvent,
            active != nil, launchID != nil, !isStarting, cleanupTask == nil
        else {
            throw RuntimeError.exitedDuringStartup
        }
        try SupervisorRestoreJournal.requireClearForStartup(directory: directory, completingRestore: nil)

        let job = try await session.jobs.start(.coreUpdate)
        var stoppedForSwap = false
        let previousVersion = installedCoreVersion
        let previousImage = await session.image

        do {
            let channel = await session.status.currentChannel
            let latestVersion: String?
            if requestedVersion == nil {
                latestVersion = try await coreUpdateChecker.refresh(channel: channel)
            } else {
                latestVersion = await coreUpdateChecker.currentLatestVersion()
            }
            let targetVersion = try Self.resolveCoreUpdateTarget(
                requestedVersion: requestedVersion,
                installedVersion: previousVersion,
                latestVersion: latestVersion
            )

            let repository = await session.status.currentCoreImage ?? CoreUpdateChecker.defaultImageRepository
            let reference = CoreUpdateChecker.imageReference(for: targetVersion, repository: repository)
            _ = await session.jobs.updateProgress(job.id, progress: 10, stage: "downloading")
            report(.progress("Downloading Home Assistant Core \(targetVersion)"))
            let newImage = try await installedImage(store: session.store, reference: reference, report: report)
            guard try await newImage.config(for: .current).config != nil else {
                throw RuntimeError.imageConfiguration
            }
            let newDigest = try await newImage.descriptor(for: .current).digest
            _ = await session.jobs.updateProgress(job.id, progress: 65, stage: "downloading")

            if backup {
                _ = await session.jobs.updateProgress(job.id, progress: 70, stage: "backup")
                report(.progress("Backing up Home Assistant Core before update"))
                try await createCorePreUpdateBackup(
                    session: session, image: previousImage, coreVersion: previousVersion
                )
            }

            _ = await session.jobs.updateProgress(job.id, progress: 85, stage: "restarting")
            report(.progress("Updating Home Assistant Core to \(targetVersion)"))
            stoppedForSwap = true
            try await stopActive(graceful: true)
            launchID = nil

            await session.updateImage(newImage)
            installedCoreVersion = targetVersion

            let endpoints = try await startSupervised(
                report: report, decision: .ready, completingRestore: nil, completingCoreUpdate: job.id
            )
            try SupervisorSetup.saveCoreImage(version: targetVersion, digest: newDigest, directory: directory)
            let completed = try await session.jobs.succeed(job.id, reference: targetVersion)
            try? await notifyCore(completed, image: newImage)
            report(.endpoints(endpoints))
            await emitCoreUpdateAvailability()
        } catch {
            let original = error
            var rolledBack = false
            if stoppedForSwap {
                await session.updateImage(previousImage)
                installedCoreVersion = previousVersion
                report(.progress("Rolling back Home Assistant Core to \(previousVersion)"))
                try? await stopActive(graceful: false)
                launchID = nil
                if let endpoints = try? await startSupervised(
                    report: report, decision: .ready, completingRestore: nil, completingCoreUpdate: job.id
                ) {
                    rolledBack = true
                    report(.endpoints(endpoints))
                } else {
                    report(.failed("Core update failed and rollback could not restart Core. Open Logs for details."))
                }
            }
            let failed = try? await session.jobs.fail(job.id, message: original.localizedDescription)
            if let failed, !stoppedForSwap || rolledBack {
                try? await notifyCore(failed, image: previousImage)
            }
            throw original
        }
    }

    private func createCorePreUpdateBackup(
        session: SupervisorRuntimeSession, image: Image, coreVersion: String
    ) async throws {
        let backupSlug = String(UUID().uuidString.lowercased().prefix(8))
        let options = SupervisorBackupRequest(
            type: .partial, name: "core_\(coreVersion)",
            password: nil, compressed: true,
            includeHomeAssistant: true, includeDatabase: true,
            folders: [], addons: [], background: false,
            locations: [.local], extra: [:], filename: nil
        )
        let archiveRequest = try options.archiveInput(
            slug: backupSlug, date: Date(), resolvedAddons: [], repositories: []
        )
        let maxArchiveBytes: UInt64 = 32 * 1024 * 1024 * 1024
        let maxExpandedBytes: Int64 = 64 * 1024 * 1024 * 1024
        let maxEntries = 1_000_000
        let workspaceID = UUID()
        let workspace = try await session.storage.createWorkspace(job: workspaceID, slug: backupSlug, location: .local)
        let output = workspace.appendingPathComponent("output", isDirectory: true)
        let config = try SupervisorConfigurationLayout.configuration(directory: directory)
        do {
            try await SupervisorBackupPipeline.archive(
                coreSocket: session.coreSocket, image: image, workspace: output,
                config: config, ssl: nil, folders: [:], addons: [],
                includeHomeAssistant: true, coreVersion: coreVersion,
                request: archiveRequest, maxArchiveBytes: maxArchiveBytes
            )
            let inspection = try SupervisorBackupMetadataInspector.inspect(
                workspace: output, maxArchiveBytes: maxArchiveBytes
            )
            _ = try await BackupArchiveValidator.validateWithTimeout(
                workspace: output, seal: inspection.seal, password: nil,
                maxEntries: maxEntries, maxBytes: maxExpandedBytes,
                currentCoreVersion: coreVersion
            )
            try await session.storage.publishInspected(
                job: workspaceID, provisional: backupSlug, location: .local,
                inspection: inspection, maxArchiveBytes: maxArchiveBytes
            )
        } catch {
            try? await session.storage.discardWorkspaceIfPresent(job: workspaceID)
            throw error
        }
    }

    func startStoppedCore() async throws {
        if active != nil { throw SupervisorCoreControlError.alreadyRunning }
        guard let session = supervisorSession, let report = reportEvent,
            !isStarting, cleanupTask == nil
        else {
            throw RuntimeError.exitedDuringStartup
        }
        let permit = try await session.jobs.beginLifecycleChange()
        do {
            if active != nil { throw SupervisorCoreControlError.alreadyRunning }
            try SupervisorRestoreJournal.requireClearForStartup(directory: directory, completingRestore: nil)
            report(.progress("Starting Core"))
            let endpoints = try await startSupervised(
                report: report, decision: .ready,
                completingRestore: nil, existingPermit: permit)
            try await session.jobs.endLifecycleChange(permit)
            report(.endpoints(endpoints))
        } catch {
            let original = error
            do { try await session.jobs.endLifecycleChange(permit) } catch {
                throw RuntimeError.cleanup("\(original.localizedDescription) Lifecycle permit cleanup failed.")
            }
            throw original
        }
    }

    func stopRunningCore() async throws {
        if active == nil { throw SupervisorCoreControlError.notRunning }
        guard let session = supervisorSession, let report = reportEvent,
            !isStarting, cleanupTask == nil
        else {
            throw RuntimeError.exitedDuringStartup
        }
        let permit = try await session.jobs.beginLifecycleChange()
        do {
            guard active != nil else { throw SupervisorCoreControlError.notRunning }
            report(.progress("Stopping Core"))
            try await stopActive(graceful: true)
            launchID = nil
            lastCoreCPUSample = nil
            try await session.jobs.endLifecycleChange(permit)
        } catch {
            let original = error
            do { try await session.jobs.endLifecycleChange(permit) } catch {
                throw RuntimeError.cleanup("\(original.localizedDescription) Lifecycle permit cleanup failed.")
            }
            throw original
        }
    }

    func coreStats() async throws -> SupervisorAppStats {
        guard let container = active?.container else { return .zero }
        let raw = try await container.statistics(categories: .all)
        let now = ContinuousClock.now
        let cpuPercent: Double
        if let cpu = raw.cpu {
            if let previous = lastCoreCPUSample, cpu.usageUsec >= previous.usageUsec {
                let elapsed = previous.timestamp.duration(to: now)
                let elapsedUsec =
                    Double(elapsed.components.seconds) * 1_000_000.0
                    + Double(elapsed.components.attoseconds) / 1_000_000_000_000.0
                if elapsedUsec > 0 {
                    let delta = Double(cpu.usageUsec - previous.usageUsec)
                    cpuPercent = ((delta / elapsedUsec) * 100.0 * 100.0).rounded() / 100.0
                } else {
                    cpuPercent = 0.0
                }
            } else {
                cpuPercent = 0.0
            }
            lastCoreCPUSample = (cpu.usageUsec, now)
        } else {
            cpuPercent = 0.0
        }
        let memoryUsage = raw.memory?.usageBytes ?? 0
        let memoryLimit = raw.memory?.limitBytes ?? 0
        let memoryPercent: Double =
            memoryLimit > 0
            ? ((Double(memoryUsage) / Double(memoryLimit)) * 100.0 * 100.0).rounded() / 100.0
            : 0.0
        let nonLoopback = (raw.networks ?? []).filter { $0.interface != "lo" }
        let networkRx = nonLoopback.reduce(UInt64(0)) { $0 &+ $1.receivedBytes }
        let networkTx = nonLoopback.reduce(UInt64(0)) { $0 &+ $1.transmittedBytes }
        let devices = raw.blockIO?.devices ?? []
        let blkRead = devices.reduce(UInt64(0)) { $0 &+ $1.readBytes }
        let blkWrite = devices.reduce(UInt64(0)) { $0 &+ $1.writeBytes }
        return SupervisorAppStats(
            cpuPercent: cpuPercent,
            cpuUsage: (raw.cpu?.usageUsec ?? 0) * 1_000,
            cpuSystemUsage: (raw.cpu?.systemUsec ?? 0) * 1_000,
            onlineCPUs: 4,
            memoryUsage: memoryUsage,
            memoryLimit: memoryLimit,
            memoryPercent: memoryPercent,
            networkRx: networkRx,
            networkTx: networkTx,
            blkRead: blkRead,
            blkWrite: blkWrite
        )
    }

    func coreSockets() -> [CoreSocketInfo] {
        guard let session = supervisorSession else { return [] }
        return [
            CoreSocketInfo(path: session.coreSocket.path, type: "unix"),
            CoreSocketInfo(path: session.socket.path, type: "unix"),
        ]
    }

    private static func createSafeModeMarker(in directory: URL) throws {
        let configPath = try SupervisorConfigurationLayout.configuration(directory: directory).path
        let config = open(configPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard config >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(config) }
        let fd = openat(config, "safe-mode", O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0, fsync(config) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    #if DEBUG
        func supervisorRouterForTesting() throws -> SupervisorRouter {
            guard let session = supervisorSession else { throw RuntimeError.exitedDuringStartup }
            return session.service.router
        }

        func supervisorCoreSocketForTesting() throws -> URL {
            guard let session = supervisorSession else { throw RuntimeError.exitedDuringStartup }
            return session.coreSocket
        }

        func appRuntimeForTesting() throws -> (SupervisorAppRuntime, String) {
            guard let session = supervisorSession, let network = supervisorNetwork else {
                throw RuntimeError.exitedDuringStartup
            }
            return (session.appRuntime, network.gateway)
        }
    #endif

    public func startApp(_ slug: String) async throws {
        guard let session = supervisorSession else { throw SupervisorAppRuntimeError.unavailable }
        try await session.appRuntime.start(slug)
    }

    public func stopApp(_ slug: String) async throws {
        guard let session = supervisorSession else { throw SupervisorAppRuntimeError.unavailable }
        try await session.appRuntime.stop(slug)
    }

    public func restartApp(_ slug: String) async throws {
        guard let session = supervisorSession else { throw SupervisorAppRuntimeError.unavailable }
        try await session.appRuntime.restart(slug)
    }

    public func updateApp(_ slug: String) async throws {
        guard let session = supervisorSession else { throw SupervisorAppRuntimeError.unavailable }
        try await session.apps.updateApp(slug)
        let apps = await session.apps.installedApps()
        reportEvent?(.installedApps(apps))
    }

    public func updateCore() async throws {
        try await updateCore(version: nil, backup: false)
    }

    public func installedApps() async -> [InstalledApp] {
        if let session = supervisorSession {
            return await session.apps.installedApps()
        }
        let runtimeDirectory = directory.appendingPathComponent("apps/runtime", isDirectory: true)
        guard let records = try? SupervisorAppRegistry.readSnapshot(in: runtimeDirectory), !records.isEmpty else {
            return []
        }
        let appsDirectory = directory.appendingPathComponent("apps", isDirectory: true)
        if let endpoint = try? SupervisorAppsEndpoint(directory: appsDirectory) {
            return await endpoint.installedApps(from: records)
        }
        return records.map { record in
            InstalledApp(
                slug: record.slug,
                name: record.slug,
                state: InstalledApp.State(record.state),
                hasIngress: record.ingress != nil,
                sharedFolders: SupervisorSharedFolders.sharedFolders(for: record.mappings),
                usesUART: record.usesUART
            )
        }
    }

}
