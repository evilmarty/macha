import Foundation

struct SupervisorRouter: Sendable {
    let logs: SupervisorLogEndpoint
    let jobs: SupervisorJobEndpoint
    let downloads: SupervisorBackupDownloadEndpoint
    let status: SupervisorStatusEndpoint?
    let apps: SupervisorAppsEndpoint?
    let ingress: SupervisorIngress?
    let coreCheck: SupervisorCoreCheckEndpoint?
    let coreRestart: SupervisorCoreRestartEndpoint?
    let listings: SupervisorBackupListingEndpoint?
    let createBackup: SupervisorBackupCreateEndpoint?
    let restoreBackup: SupervisorBackupRestoreEndpoint?
    let uploadBackup: SupervisorBackupUploadEndpoint?
    let deleteBackup: SupervisorBackupDeleteEndpoint?

    init(logs: SupervisorLogEndpoint, jobs: SupervisorJobEndpoint,
         downloads: SupervisorBackupDownloadEndpoint, status: SupervisorStatusEndpoint? = nil,
         apps: SupervisorAppsEndpoint? = nil, ingress: SupervisorIngress? = nil,
         coreCheck: SupervisorCoreCheckEndpoint? = nil,
         coreRestart: SupervisorCoreRestartEndpoint? = nil,
         listings: SupervisorBackupListingEndpoint? = nil,
         createBackup: SupervisorBackupCreateEndpoint? = nil,
         restoreBackup: SupervisorBackupRestoreEndpoint? = nil,
         uploadBackup: SupervisorBackupUploadEndpoint? = nil,
         deleteBackup: SupervisorBackupDeleteEndpoint? = nil) {
        self.logs = logs
        self.jobs = jobs
        self.downloads = downloads
        self.status = status
        self.apps = apps
        self.ingress = ingress
        self.coreCheck = coreCheck
        self.coreRestart = coreRestart
        self.listings = listings
        self.createBackup = createBackup
        self.restoreBackup = restoreBackup
        self.uploadBackup = uploadBackup
        self.deleteBackup = deleteBackup
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        if request.target.hasPrefix("/ingress/"), let ingress {
            return await ingress.response(to: request)
        }
        guard let url = URLComponents(string: request.target),
              url.scheme == nil, url.host == nil,
              url.percentEncodedPath == url.path else {
            return .error(400, "Invalid request target")
        }
        if url.path == "/addons" || url.path.hasPrefix("/addons/") ||
            url.path == "/store" || url.path.hasPrefix("/store/") {
            guard let apps else { return .error(503, "Supervisor operation is not available") }
            return await apps.response(to: request)
        }
        switch url.path {
        case "/core/check":
            guard let coreCheck else { return .error(503, "Supervisor operation is not available") }
            return await coreCheck.response(to: request)
        case "/core/restart":
            guard let coreRestart else { return .error(503, "Supervisor operation is not available") }
            return await coreRestart.response(to: request)
        case "/supervisor/ping", "/supervisor/update", "/supervisor/options", "/core/options",
             "/info", "/core/info", "/supervisor/info", "/os/info", "/host/info", "/network/info",
             "/store", "/addons", "/mounts", "/ingress/panels", "/discovery", "/resolution/info":
            guard let status else { return .error(503, "Supervisor operation is not available") }
            return await status.response(to: request)
        case "/supervisor/logs", "/supervisor/logs/latest", "/supervisor/logs/follow":
            return logs.response(to: request)
        case "/jobs/info":
            return await jobs.info(to: request)
        case let path where path.hasPrefix("/jobs/") && path != "/jobs/info":
            return await jobs.response(to: request)
        case let path where path.hasPrefix("/backups/") && path.hasSuffix("/download"):
            return await downloads.response(to: request)
        case "/backups/new/partial":
            guard let createBackup else { return .error(503, "Supervisor operation is not available") }
            return await createBackup.response(to: request)
        case "/backups/new/upload":
            guard let uploadBackup else { return .error(503, "Supervisor operation is not available") }
            return await uploadBackup.response(to: request)
        case let path where path.hasPrefix("/backups/") && path.hasSuffix("/restore/partial"):
            guard let restoreBackup else { return .error(503, "Supervisor operation is not available") }
            return await restoreBackup.response(to: request)
        case let path where path == "/backups" || (path.hasPrefix("/backups/") && path.hasSuffix("/info")):
            guard let listings else { return .error(503, "Supervisor operation is not available") }
            return await listings.response(to: request)
        case let path where path.hasPrefix("/backups/") && path.split(separator: "/").count == 2:
            guard let deleteBackup else { return .error(503, "Supervisor operation is not available") }
            return await deleteBackup.response(to: request)
        default:
            return .error(503, "Supervisor operation is not available")
        }
    }
}
