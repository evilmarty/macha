import Foundation

enum SupervisorAPIVersion: Equatable, Sendable {
    case v1
    case v2
}

struct SupervisorRouter: Sendable {
    let logs: SupervisorLogEndpoint
    let jobs: SupervisorJobEndpoint
    let downloads: SupervisorBackupDownloadEndpoint
    let status: SupervisorStatusEndpoint?
    let apps: SupervisorAppsEndpoint?
    let ingress: SupervisorIngress?
    let auth: SupervisorAuthEndpoint?
    let services: SupervisorServicesEndpoint?
    let discovery: SupervisorDiscoveryEndpoint?
    let resolution: SupervisorResolutionEndpoint?
    let security: SupervisorSecurityEndpoint?
    let time: SupervisorTimeEndpoint?
    let host: SupervisorHostEndpoint?
    let network: SupervisorNetworkEndpoint?
    let hardware: SupervisorHardwareEndpoint?
    let platformPlugins: SupervisorPlatformPluginsEndpoint?
    let coreCheck: SupervisorCoreCheckEndpoint?
    let coreRestart: SupervisorCoreRestartEndpoint?
    let coreControl: SupervisorCoreControlEndpoint?
    let coreLogs: SupervisorLogEndpoint?
    let listings: SupervisorBackupListingEndpoint?
    let createBackup: SupervisorBackupCreateEndpoint?
    let restoreBackup: SupervisorBackupRestoreEndpoint?
    let uploadBackup: SupervisorBackupUploadEndpoint?
    let deleteBackup: SupervisorBackupDeleteEndpoint?
    let backupLifecycle: SupervisorBackupLifecycleEndpoint?
    let mounts: SupervisorMountsEndpoint?

    init(logs: SupervisorLogEndpoint, jobs: SupervisorJobEndpoint,
         downloads: SupervisorBackupDownloadEndpoint, status: SupervisorStatusEndpoint? = nil,
         apps: SupervisorAppsEndpoint? = nil, ingress: SupervisorIngress? = nil,
         auth: SupervisorAuthEndpoint? = nil,
         services: SupervisorServicesEndpoint? = nil,
         discovery: SupervisorDiscoveryEndpoint? = nil,
         resolution: SupervisorResolutionEndpoint? = nil,
         security: SupervisorSecurityEndpoint? = nil,
         time: SupervisorTimeEndpoint? = nil,
         host: SupervisorHostEndpoint? = nil,
         network: SupervisorNetworkEndpoint? = nil,
         hardware: SupervisorHardwareEndpoint? = nil,
         platformPlugins: SupervisorPlatformPluginsEndpoint? = nil,
         coreCheck: SupervisorCoreCheckEndpoint? = nil,
         coreRestart: SupervisorCoreRestartEndpoint? = nil,
         coreControl: SupervisorCoreControlEndpoint? = nil,
         coreLogs: SupervisorLogEndpoint? = nil,
         listings: SupervisorBackupListingEndpoint? = nil,
         createBackup: SupervisorBackupCreateEndpoint? = nil,
         restoreBackup: SupervisorBackupRestoreEndpoint? = nil,
         uploadBackup: SupervisorBackupUploadEndpoint? = nil,
         deleteBackup: SupervisorBackupDeleteEndpoint? = nil,
         backupLifecycle: SupervisorBackupLifecycleEndpoint? = nil,
         mounts: SupervisorMountsEndpoint? = nil) {
        self.logs = logs
        self.jobs = jobs
        self.downloads = downloads
        self.status = status
        self.apps = apps
        self.ingress = ingress
        self.auth = auth
        self.services = services
        self.discovery = discovery
        self.resolution = resolution
        self.security = security
        self.time = time
        self.host = host
        self.network = network
        self.hardware = hardware
        self.platformPlugins = platformPlugins
        self.coreCheck = coreCheck
        self.coreRestart = coreRestart
        self.coreControl = coreControl
        self.coreLogs = coreLogs
        self.listings = listings
        self.createBackup = createBackup
        self.restoreBackup = restoreBackup
        self.uploadBackup = uploadBackup
        self.deleteBackup = deleteBackup
        self.backupLifecycle = backupLifecycle
        self.mounts = mounts
    }

    func response(to request: SupervisorHTTPRequest) async -> SupervisorHTTPResponse {
        if request.target.hasPrefix("/ingress/"), let ingress {
            return await ingress.response(to: request)
        }
        if request.target.hasPrefix("/v2/ingress/"), let ingress {
            let strippedTarget = String(request.target.dropFirst("/v2".count))
            let strippedRequest = SupervisorHTTPRequest(
                method: request.method, target: strippedTarget, range: request.range,
                body: request.body, upload: request.upload, contentType: request.contentType,
                accept: request.accept, upgrade: request.upgrade, forwardHeaders: request.forwardHeaders
            )
            return await ingress.response(to: strippedRequest)
        }
        guard let url = URLComponents(string: request.target),
              url.scheme == nil, url.host == nil,
              url.percentEncodedPath == url.path else {
            return .error(400, "Invalid request target")
        }
        let version: SupervisorAPIVersion
        let versionedPath: String
        let versionedTarget: String
        if url.path == "/v2" || url.path.hasPrefix("/v2/") {
            version = .v2
            let strippedPath = String(url.path.dropFirst("/v2".count))
            versionedPath = strippedPath.isEmpty ? "/" : strippedPath
            let strippedTarget = String(request.target.dropFirst("/v2".count))
            versionedTarget = strippedTarget.isEmpty ? "/" : strippedTarget
        } else {
            version = .v1
            versionedPath = url.path
            versionedTarget = request.target
        }
        if version == .v2 {
            // V1-only legacy routes are not registered on /v2.
            if versionedPath.hasPrefix("/homeassistant/") ||
                versionedPath == "/addons" || versionedPath.hasPrefix("/addons/") ||
                versionedPath == "/store/addons" || versionedPath.hasPrefix("/store/addons/") ||
                versionedPath.hasPrefix("/network/interface/") ||
                versionedPath.hasPrefix("/app/") ||
                versionedPath == "/refresh_updates" ||
                versionedPath == "/available_updates" ||
                versionedPath == "/reload_updates" {
                return .error(404, "Not Found")
            }
        } else {
            // V2-only routes are not registered on V1.
            if versionedPath == "/apps" || versionedPath.hasPrefix("/apps/") ||
                versionedPath == "/store/apps" || versionedPath.hasPrefix("/store/apps/") ||
                versionedPath.hasPrefix("/network/interfaces/") {
                return .error(404, "Not Found")
            }
        }
        let normalizedRequest: SupervisorHTTPRequest
        let normalizedPath: String
        if version == .v1, versionedPath.hasPrefix("/homeassistant/") {
            normalizedPath = "/core/" + versionedPath.dropFirst("/homeassistant/".count)
            let normalizedTarget = "/core/" + versionedTarget.dropFirst("/homeassistant/".count)
            normalizedRequest = SupervisorHTTPRequest(
                method: request.method, target: normalizedTarget, range: request.range,
                body: request.body, upload: request.upload, contentType: request.contentType,
                accept: request.accept, upgrade: request.upgrade, forwardHeaders: request.forwardHeaders
            )
        } else if version == .v2 {
            normalizedPath = versionedPath
            normalizedRequest = SupervisorHTTPRequest(
                method: request.method, target: versionedTarget, range: request.range,
                body: request.body, upload: request.upload, contentType: request.contentType,
                accept: request.accept, upgrade: request.upgrade, forwardHeaders: request.forwardHeaders
            )
        } else {
            normalizedPath = versionedPath
            normalizedRequest = request
        }
        if normalizedPath == "/addons" || normalizedPath.hasPrefix("/addons/") ||
            normalizedPath == "/apps" || normalizedPath.hasPrefix("/apps/") ||
            normalizedPath == "/store" || normalizedPath.hasPrefix("/store/") {
            guard let apps else { return .error(503, "Supervisor operation is not available") }
            return await apps.response(to: normalizedRequest, version: version)
        }
        if normalizedPath == "/mounts" || normalizedPath.hasPrefix("/mounts/") {
            if let mounts {
                return await mounts.response(to: normalizedRequest)
            }
            if normalizedPath != "/mounts" {
                return .error(503, "Supervisor operation is not available")
            }
        }
        if normalizedPath == "/services" || normalizedPath.hasPrefix("/services/") {
            guard let services else { return .error(503, "Supervisor operation is not available") }
            return await services.response(to: normalizedRequest, version: version)
        }
        if normalizedPath == "/discovery" || normalizedPath.hasPrefix("/discovery/") {
            guard let discovery else { return .error(503, "Supervisor operation is not available") }
            return await discovery.response(to: normalizedRequest, version: version)
        }
        if normalizedPath.hasPrefix("/resolution/") {
            guard let resolution else { return .error(503, "Supervisor operation is not available") }
            return await resolution.response(to: normalizedRequest)
        }
        if normalizedPath.hasPrefix("/security/") {
            guard let security else { return .error(503, "Supervisor operation is not available") }
            return await security.response(to: normalizedRequest)
        }
        if normalizedPath.hasPrefix("/time/") {
            guard let time else { return .error(503, "Supervisor operation is not available") }
            return await time.response(to: normalizedRequest)
        }
        if normalizedPath.hasPrefix("/host/"), normalizedPath != "/host/info" {
            guard let host else { return .error(503, "Supervisor operation is not available") }
            return await host.response(to: normalizedRequest, version: version)
        }
        if normalizedPath.hasPrefix("/network/") {
            if let network {
                return await network.response(to: normalizedRequest, version: version)
            }
            if normalizedPath != "/network/info" {
                return .error(503, "Supervisor operation is not available")
            }
        }
        if normalizedPath.hasPrefix("/hardware/") {
            guard let hardware else { return .error(503, "Supervisor operation is not available") }
            return hardware.response(to: normalizedRequest)
        }
        if SupervisorPlatformPluginsEndpoint.handles(path: normalizedPath) {
            guard let platformPlugins else { return .error(503, "Supervisor operation is not available") }
            return platformPlugins.response(to: normalizedRequest, version: version)
        }
        switch normalizedPath {
        case "/auth", "/auth/reset", "/auth/cache", "/auth/list":
            guard let auth else { return .error(503, "Supervisor operation is not available") }
            return await auth.response(to: normalizedRequest)
        case "/core/check":
            guard let coreCheck else { return .error(503, "Supervisor operation is not available") }
            return await coreCheck.response(to: normalizedRequest)
        case "/core/restart":
            guard let coreRestart else { return .error(503, "Supervisor operation is not available") }
            return await coreRestart.response(to: normalizedRequest)
        case "/core/start", "/core/stop", "/core/rebuild", "/core/update", "/core/stats", "/core/sockets":
            guard let coreControl else { return .error(503, "Supervisor operation is not available") }
            return await coreControl.response(to: normalizedRequest, version: version)
        case let path where path == "/core/logs" || path.hasPrefix("/core/logs/"):
            guard let coreLogs else { return .error(503, "Supervisor operation is not available") }
            return coreLogs.response(to: normalizedRequest, logPath: "/core/logs")
        case "/supervisor/ping", "/supervisor/update", "/supervisor/options", "/supervisor/stats",
             "/supervisor/reload", "/supervisor/restart", "/supervisor/repair",
             "/available_updates", "/refresh_updates", "/reload_updates",
             "/core/options",
             "/info", "/core/info", "/supervisor/info", "/os/info", "/host/info", "/network/info",
             "/mounts", "/ingress/panels":
            guard let status else { return .error(503, "Supervisor operation is not available") }
            return await status.response(to: normalizedRequest, version: version)
        case let path where path == "/supervisor/logs" || path.hasPrefix("/supervisor/logs/"):
            return logs.response(to: normalizedRequest)
        case "/jobs/info":
            return await jobs.info(to: normalizedRequest)
        case "/jobs/options":
            return await jobs.options(to: normalizedRequest)
        case "/jobs/reset":
            return await jobs.reset(to: normalizedRequest)
        case let path where path.hasPrefix("/jobs/"):
            return await jobs.response(to: normalizedRequest)
        case let path where path.hasPrefix("/backups/") && path.hasSuffix("/download"):
            return await downloads.response(to: normalizedRequest)
        case "/backups/new/partial", "/backups/new/full":
            guard let createBackup else { return .error(503, "Supervisor operation is not available") }
            return await createBackup.response(to: normalizedRequest, version: version)
        case "/backups/new/upload":
            guard let uploadBackup else { return .error(503, "Supervisor operation is not available") }
            return await uploadBackup.response(to: normalizedRequest)
        case let path where path.hasPrefix("/backups/") &&
                (path.hasSuffix("/restore/partial") || path.hasSuffix("/restore/full")):
            guard let restoreBackup else { return .error(503, "Supervisor operation is not available") }
            return await restoreBackup.response(to: normalizedRequest, version: version)
        case "/backups/options", "/backups/reload", "/backups/freeze", "/backups/thaw":
            guard let backupLifecycle else { return .error(503, "Supervisor operation is not available") }
            return await backupLifecycle.response(to: normalizedRequest)
        case let path where path == "/backups" || path == "/backups/info" ||
                (path.hasPrefix("/backups/") && path.hasSuffix("/info")):
            guard let listings else { return .error(503, "Supervisor operation is not available") }
            return await listings.response(to: normalizedRequest, version: version)
        case let path where path.hasPrefix("/backups/") && path.split(separator: "/").count == 2:
            guard let deleteBackup else { return .error(503, "Supervisor operation is not available") }
            return await deleteBackup.response(to: normalizedRequest)
        default:
            return .error(404, "Not Found")
        }
    }
}
