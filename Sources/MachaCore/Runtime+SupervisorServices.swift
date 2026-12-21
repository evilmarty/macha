import Containerization
import Foundation

extension MachaRuntime {
    func supervisorFacts(image: Image, apps: SupervisorAppsEndpoint) async throws -> SupervisorStatusEndpoint.Facts {
        guard let network = supervisorNetwork else { throw RuntimeError.exitedDuringStartup }
        let filesystem = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let total = (filesystem[.systemSize] as? NSNumber)?.doubleValue,
              let free = (filesystem[.systemFreeSize] as? NSNumber)?.doubleValue else {
            throw RuntimeError.startup("Unable to read storage capacity.")
        }
        let summary = try await apps.supervisorSummary()
        let latestCoreVersion = await coreUpdateChecker.currentLatestVersion()
        let latestOSVersion = await macOSUpdateChecker.currentLatestVersion()
        let latestMachaVersion = await machaUpdateChecker.currentLatestVersion()
        let internet = await coreUpdateChecker.internetAvailable()
        let gib = Double(1024 * 1024 * 1024)
        return .init(supervisorVersion: MachaVersion.currentAppVersion(),
                     supervisorVersionLatest: latestMachaVersion,
                     coreVersion: installedCoreVersion,
                     coreVersionLatest: latestCoreVersion, image: image.digest,
                     guestAddress: network.guest, gateway: network.gateway, subnet: network.subnet,
                     hostname: Host.current().localizedName ?? "macha",
                     operatingSystem: SupervisorStatusEndpoint.hostOperatingSystemString(),
                     osVersionLatest: latestOSVersion,
                     board: SupervisorStatusEndpoint.hostBoardString(),
                     architecture: "aarch64", port: 8123, ssl: false, diskFree: free / gib,
                     diskTotal: total / gib, diskUsed: (total - free) / gib,
                     healthy: cleanupFailure == nil, internetAvailable: internet,
                     addons: summary.addons, addonsRepositories: summary.repositories,
                     features: ["mount", "disk"] + (allowHostPowerControl ? ["reboot", "shutdown"] : []))
    }

    func performHostPowerAction(_ action: HostPowerAction) async throws {
        do { try supervisorLog.record("Host \(action.rawValue) requested by Home Assistant") }
        catch { UnifiedLogging.supervisor.error("unable to write host power log") }
        try? await Task.sleep(for: .milliseconds(250))
        do {
            try await stop()
            try SupervisorHostEndpoint.sendLoginWindowPowerEvent(action)
        } catch {
            do { try supervisorLog.record("Host \(action.rawValue) failed: \(error.localizedDescription)") }
            catch { UnifiedLogging.supervisor.error("unable to write host power failure log") }
            reportEvent?(.failed(error.localizedDescription))
            throw error
        }
    }

    func notifyCore(_ job: SupervisorJob, image: Image) async throws {
        _ = try currentCore()
        guard let session = supervisorSession else { throw RuntimeError.exitedDuringStartup }
        _ = try await CoreSupervisorControl.run(socket: session.coreSocket,
                                                request: SupervisorJobEndpoint.event(for: job))
    }

    func retrySupervisorNotifications(_ session: SupervisorRuntimeSession, generation: UUID) async {
        var reportedFailure = false
        while !Task.isCancelled, launchID == generation {
            do {
                try await session.service.retryNotifications()
                reportedFailure = false
            } catch {
                if !reportedFailure {
                    do { try supervisorLog.record("Supervisor job notifications will be retried.") }
                    catch { UnifiedLogging.supervisor.error("unable to write Supervisor notification warning") }
                    reportedFailure = true
                }
            }
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
        }
    }

    func expireSupervisorBackups(_ session: SupervisorRuntimeSession, generation: UUID) async {
        while !Task.isCancelled, launchID == generation {
            do {
                let permit = try await session.jobs.beginLifecycleChange()
                do {
                    try await session.storage.expireCloudBackups(olderThan: Date().addingTimeInterval(-48 * 60 * 60))
                    try await session.jobs.endLifecycleChange(permit)
                } catch {
                    do { try await session.jobs.endLifecycleChange(permit) }
                    catch { UnifiedLogging.supervisor.error("unable to release backup retention permit") }
                    throw error
                }
            } catch SupervisorJobError.busy {
                // Retry when the current operation has finished.
            } catch {
                do { try supervisorLog.record("Temporary backup cleanup failed: \(error.localizedDescription)") }
                catch { UnifiedLogging.supervisor.error("unable to write backup retention warning") }
            }
            do { try await Task.sleep(for: .seconds(3600)) }
            catch { return }
        }
    }

    func stopForRestore(_ job: SupervisorJob) async throws {
        guard let session = supervisorSession else { throw SupervisorJobError.invalidTransition }
        try await session.jobs.authorizeRestoreLifecycle(job.id)
        reportEvent?(.progress("Restoring Home Assistant"))
        try await session.appRuntime.suspend()
        try await stopActive(graceful: true)
        launchID = nil
    }


    func restartForRestore(_ job: SupervisorJob) async throws {
        guard let report = reportEvent else { throw SupervisorJobError.invalidTransition }
        _ = try await startRestoredCore(job: job, report: report)
    }

    func finalizeRestore(_ job: SupervisorJob) throws {
        try SupervisorRestoreJournal(directory: directory).finalize(job: job)
    }

    func restoreNeedsAttention() {
        reportEvent?(.failed("Restore requires manual recovery. Restart the Mac before retrying."))
    }

    func reportInstalledApps(_ installed: [InstalledApp]) {
        reportEvent?(.installedApps(installed))
    }

    func reportCoreRestartRequired(_ required: Bool) {
        reportEvent?(.coreRestartRequired(required))
    }

    static func backupActivity(for job: SupervisorJob?, progress: Double?) -> CoreBackupActivity? {
        guard let job, job.state == .running else { return nil }
        switch job.kind {
        case .backup:
            return .backingUp(progress)
        case .restore:
            return .restoring(progress)
        case .coreUpdate where job.stage == "backup":
            return .backingUp(progress)
        default:
            return nil
        }
    }

    func reportJobProgress(_ job: SupervisorJob?) {
        guard let job, job.state == .running else {
            reportEvent?(.coreBackupActivity(nil))
            reportEvent?(.operationProgress([]))
            return
        }
        let fraction = job.progress.map { Double(min(max($0, 0), 100)) / 100.0 }
        reportEvent?(.coreBackupActivity(Self.backupActivity(for: job, progress: fraction)))
        guard let fraction else {
            reportEvent?(.operationProgress([]))
            return
        }
        if job.kind == .coreUpdate && job.stage == "downloading" {
            reportEvent?(.operationProgress([]))
            return
        }
        reportEvent?(.operationProgress([fraction]))
    }

}
