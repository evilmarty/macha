import CoreFoundation
import Foundation

extension SupervisorAppsEndpoint {
    func operation(
        _ action: String, slug: String, requestedVersion: String? = nil,
        request: SupervisorHTTPRequest
    ) async -> SupervisorHTTPResponse {
        guard let runtime, let appJobs else { return .error(503, "App operation is not available") }
        guard SupervisorAppRecord.validSlug(slug), request.range == nil, request.upload == nil else {
            return .error(400, "Invalid app request")
        }
        let body: [String: Any]
        if request.body.isEmpty {
            body = [:]
        } else if let parsed = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
            body = parsed
        } else {
            return .error(400, "Invalid app request")
        }
        do {
            let existing = try await runtime.registry.get(slug)
            let kind: SupervisorJob.Kind
            let background: Bool
            let work: SupervisorAppJobs.Operation
            switch action {
            case "install", "update":
                guard Set(body.keys).isSubset(of: action == "update" ? ["background", "backup"] : ["background"]),
                    let requestedBackground = Self.requestBoolean("background", in: body),
                    let backup = Self.requestBoolean("backup", in: body)
                else {
                    return .error(400, "Unsupported app operation options")
                }
                guard action == "install" ? existing == nil : existing != nil else {
                    return .error(409, action == "install" ? "App is already installed" : "App is not installed")
                }
                let definition = try await definition(for: slug)
                if let requestedVersion, requestedVersion != definition.version {
                    return .error(404, "App version \(requestedVersion) not found")
                }
                if action == "update", existing?.version == definition.version {
                    return .error(409, "No app update is available")
                }
                if action == "update", let existing, let encodedSchema = definition.optionsSchema {
                    guard let options = try JSONSerialization.jsonObject(with: existing.options) as? [String: Any],
                        let schema = try JSONSerialization.jsonObject(with: encodedSchema) as? [String: Any]
                    else {
                        throw SupervisorAppRegistryError.invalidRecord
                    }
                    try SupervisorAppOptions.validate(options, schema: schema)
                }
                kind = action == "install" ? .appInstall : .appUpdate
                background = requestedBackground
                let notifyPanel = self.notifyPanel
                if action == "update", existing?.ingress?.panel == true, notifyPanel == nil {
                    return .error(503, "Panel synchronization is unavailable")
                }
                let backupHandler = preUpdateBackup.withLock { $0 }
                if action == "update", backup, backupHandler == nil {
                    return .error(503, "Backup service is unavailable")
                }
                let previousVersion = existing?.version ?? ""
                work = {
                    if action == "install" {
                        try await runtime.prepare(definition)
                    } else {
                        if backup, let backupHandler {
                            try await backupHandler(slug, previousVersion)
                        }
                        try await runtime.update(definition)
                        if let previous = existing?.ingress, previous.panel {
                            let updated = try await runtime.registry.get(slug)?.ingress
                            if updated != previous {
                                guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                                try await notifyPanel(slug, false)
                                if updated?.panel == true { try await notifyPanel(slug, true) }
                            }
                        }
                    }
                }
            case "rebuild":
                guard let existing else { return .error(404, "App not found") }
                guard Set(body.keys).isSubset(of: ["background", "force"]),
                    let requestedBackground = Self.requestBoolean("background", in: body),
                    Self.requestBoolean("force", in: body) != nil
                else {
                    return .error(400, "Unsupported app operation options")
                }
                let definition = try await definition(for: slug)
                let notifyPanel = self.notifyPanel
                if existing.ingress?.panel == true, notifyPanel == nil {
                    return .error(503, "Panel synchronization is unavailable")
                }
                kind = .appRebuild
                background = requestedBackground
                work = {
                    try await runtime.rebuild(definition)
                    if let previous = existing.ingress, previous.panel {
                        let updated = try await runtime.registry.get(slug)?.ingress
                        if updated != previous {
                            guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                            try await notifyPanel(slug, false)
                            if updated?.panel == true { try await notifyPanel(slug, true) }
                        }
                    }
                }
            case "start", "stop", "restart", "uninstall":
                guard existing != nil else { return .error(404, "App not found") }
                guard Set(body.keys).isSubset(of: action == "uninstall" ? ["remove_config"] : []),
                    let removeConfig = Self.requestBoolean("remove_config", in: body)
                else {
                    return .error(400, "Unsupported app operation options")
                }
                background = false
                switch action {
                case "start":
                    kind = .appStart
                    work = { try await runtime.start(slug) }
                case "stop":
                    kind = .appStop
                    work = { try await runtime.stop(slug) }
                case "restart":
                    kind = .appRestart
                    work = { try await runtime.restart(slug) }
                default:
                    kind = .appRemove
                    let ingress = self.ingress
                    let notifyPanel = self.notifyPanel
                    if existing?.ingress?.panel == true, notifyPanel == nil {
                        return .error(503, "Panel synchronization is unavailable")
                    }
                    work = {
                        try await runtime.remove(slug, removeData: removeConfig)
                        await ingress?.revoke(slug)
                        if existing?.ingress?.panel == true {
                            guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                            try await notifyPanel(slug, false)
                        }
                    }
                }
            case "options":
                guard let existing else { return .error(404, "App not found") }
                guard !body.isEmpty,
                    Set(body.keys).isSubset(of: [
                        "options", "ingress_panel", "boot", "auto_update", "watchdog", "network", "audio_input",
                        "audio_output",
                    ]),
                    body["ingress_panel"] == nil || Self.requestBoolean("ingress_panel", in: body) != nil,
                    body["auto_update"] == nil || Self.requestBoolean("auto_update", in: body) != nil,
                    body["watchdog"] == nil || Self.requestBoolean("watchdog", in: body) != nil
                else {
                    return .error(400, "Unsupported app configuration")
                }
                let panel = body["ingress_panel"] == nil ? nil : Self.requestBoolean("ingress_panel", in: body)
                let autoUpdate = body["auto_update"] == nil ? nil : Self.requestBoolean("auto_update", in: body)
                let watchdog = body["watchdog"] == nil ? nil : Self.requestBoolean("watchdog", in: body)
                let audioInput: String??
                if let rawAudioInput = body["audio_input"] {
                    if rawAudioInput is NSNull {
                        audioInput = .some(nil)
                    } else if let text = rawAudioInput as? String, HostAudioDeviceInfo.isValidProfileName(text) {
                        guard existing.usesAudio else {
                            return .error(400, "App does not support audio")
                        }
                        audioInput = .some(text)
                    } else {
                        return .error(400, "Invalid app audio_input option")
                    }
                } else {
                    audioInput = nil
                }
                let audioOutput: String??
                if let rawAudioOutput = body["audio_output"] {
                    if rawAudioOutput is NSNull {
                        audioOutput = .some(nil)
                    } else if let text = rawAudioOutput as? String, HostAudioDeviceInfo.isValidProfileName(text) {
                        guard existing.usesAudio else {
                            return .error(400, "App does not support audio")
                        }
                        audioOutput = .some(text)
                    } else {
                        return .error(400, "Invalid app audio_output option")
                    }
                } else {
                    audioOutput = nil
                }
                let boot: SupervisorAppBoot?
                if let rawBoot = body["boot"] {
                    guard let text = rawBoot as? String, let parsed = SupervisorAppBoot(rawValue: text) else {
                        return .error(400, "Unsupported app configuration")
                    }
                    guard !(existing.bootConfig == .manualOnly && parsed == .auto) else {
                        return .error(400, "App boot cannot be set to auto")
                    }
                    boot = parsed
                } else {
                    boot = nil
                }
                let updatedPorts: [SupervisorAppPort]?
                if let rawNetwork = body["network"] {
                    let catalogApp = try await loadApps().first(where: { $0.slug == slug })
                    if rawNetwork is NSNull {
                        if let catalogApp {
                            updatedPorts = try SupervisorAppDefinition(
                                slug: catalogApp.slug,
                                configuration: catalogApp.config
                            ).ports
                        } else {
                            updatedPorts = []
                        }
                    } else {
                        guard let mapping = rawNetwork as? [String: Any] else {
                            return .error(400, "Unsupported app network configuration")
                        }
                        let allowedKeys: Set<String>
                        if let declared = catalogApp?.config["ports"] as? [String: Any] {
                            allowedKeys = Set(declared.keys)
                        } else {
                            allowedKeys = Set(existing.ports.map(\.key))
                        }
                        var byKey = Dictionary(uniqueKeysWithValues: existing.ports.map { ($0.key, $0) })
                        for (name, rawValue) in mapping {
                            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
                            guard parts.count == 2,
                                let guest = UInt16(parts[0]), guest > 0,
                                let transport = SupervisorAppPort.Transport(rawValue: String(parts[1])),
                                allowedKeys.contains(name)
                            else {
                                return .error(400, "Unsupported app network configuration")
                            }
                            if rawValue is NSNull {
                                byKey.removeValue(forKey: name)
                                continue
                            }
                            guard let number = rawValue as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                                number.doubleValue.rounded(.towardZero) == number.doubleValue,
                                let host = UInt16(exactly: number.int64Value), host > 0
                            else {
                                return .error(400, "Unsupported app network configuration")
                            }
                            if let ingress = existing.ingress, transport == .tcp, guest == ingress.port {
                                return .error(400, "Unsupported app network configuration")
                            }
                            byKey[name] = SupervisorAppPort(host: host, guest: guest, transport: transport)
                        }
                        let candidate = byKey.values.sorted {
                            $0.key < $1.key
                        }
                        guard candidate.count <= 64,
                            Set(candidate.map { "\($0.host)/\($0.transport.rawValue)" }).count == candidate.count
                        else {
                            return .error(400, "Unsupported app network configuration")
                        }
                        updatedPorts = candidate
                    }
                } else {
                    updatedPorts = nil
                }
                let data: Data?
                if let raw = body["options"] {
                    if raw is NSNull {
                        let app = try await loadApps().first(where: { $0.slug == slug })
                        let defaults = app?.config["options"] as? [String: Any] ?? [:]
                        guard JSONSerialization.isValidJSONObject(defaults) else {
                            return .error(400, "Unsupported app configuration")
                        }
                        data = try JSONSerialization.data(withJSONObject: defaults, options: [.sortedKeys])
                    } else {
                        guard let options = raw as? [String: Any], JSONSerialization.isValidJSONObject(options) else {
                            return .error(400, "Unsupported app configuration")
                        }
                        let validated: [String: Any]
                        if let schema = try await optionsSchema(for: existing) {
                            validated = try SupervisorAppOptions.validate(
                                options, schema: schema, resolveSecret: secretResolver()
                            )
                        } else {
                            validated = options
                        }
                        data = try JSONSerialization.data(withJSONObject: validated, options: [.sortedKeys])
                    }
                } else {
                    data = nil
                }
                guard panel == nil || existing.ingress != nil else {
                    return .error(400, "App does not support ingress")
                }
                let notifyPanel = self.notifyPanel
                guard panel == nil || notifyPanel != nil else {
                    return .error(503, "Panel synchronization is unavailable")
                }
                kind = .appOptions
                background = false
                work = {
                    try await runtime.configure(
                        slug, options: data, panel: panel,
                        boot: boot, autoUpdate: autoUpdate, watchdog: watchdog,
                        ports: updatedPorts,
                        audioInput: audioInput, audioOutput: audioOutput)
                    if let panel {
                        guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                        try await notifyPanel(slug, panel)
                    }
                }
            default:
                return .error(404, "App operation is not available")
            }

            let (job, task) = try await appJobs.start(kind, slug: slug, operation: work)
            if background {
                return try json(["result": "ok", "data": ["job_id": job.hexID]])
            }
            _ = try await task.value
            return try json(["result": "ok", "data": [:] as [String: Any]])
        } catch SupervisorJobError.busy {
            return .error(409, "Another Supervisor operation is running")
        } catch SupervisorJobError.recoveryRequired {
            return .error(409, "An interrupted operation requires attention")
        } catch SupervisorAppRegistryError.notFound {
            return .error(404, "App not found")
        } catch SupervisorAppRegistryError.invalidTransition {
            return .error(409, "App cannot change state")
        } catch let error as SupervisorAppDefinitionError {
            report("App \(slug) \(action) rejected due to invalid or unsupported metadata.")
            return .error(400, error.localizedDescription)
        } catch let error as SupervisorAppBuildError {
            report("App \(slug) \(action) build failed: \(error.localizedDescription)")
            switch error {
            case .missingDockerfile, .invalidBuildConfig:
                return .error(400, error.localizedDescription)
            case .builderUnavailable:
                return .error(503, error.localizedDescription)
            case .buildFailed:
                return .error(500, error.localizedDescription)
            }
        } catch let error as SupervisorAppOptionsError {
            return .error(400, error.localizedDescription)
        } catch let error as SupervisorAppLogsError {
            return .error(409, error.localizedDescription)
        } catch is SupervisorPanelNotificationError {
            return .error(502, "App changed, but Home Assistant could not synchronize its sidebar panel")
        } catch SupervisorAppRuntimeError.unavailable {
            return .error(503, "App runtime is unavailable")
        } catch SupervisorAppRuntimeError.busy {
            return .error(409, "App is already changing state")
        } catch SupervisorAppRuntimeError.alreadyRunning {
            return .error(409, "App is running")
        } catch SupervisorAppRuntimeError.notRunning {
            return .error(409, "App is not running")
        } catch SupervisorAppRuntimeError.cleanup {
            return .error(500, "App cleanup failed; recovery is required")
        } catch {
            UnifiedLogging.supervisor.error("app operation failed")
            return .error(500, "App operation failed")
        }
    }

    private static func requestBoolean(_ key: String, in body: [String: Any]) -> Bool? {
        guard let value = body[key] else { return false }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private func optionsSchema(for record: SupervisorAppRecord) async throws -> [String: Any]? {
        if let storedSchema = record.optionsSchema {
            guard let schema = try JSONSerialization.jsonObject(with: storedSchema) as? [String: Any] else {
                throw SupervisorAppRegistryError.invalidRecord
            }
            return schema
        }
        guard let app = try await loadApps().first(where: { $0.slug == record.slug }),
            app.config["version"] as? String == record.version
        else { return nil }
        return app.config["schema"] as? [String: Any]
    }

    func writeStdin(_ request: SupervisorHTTPRequest, slug: String) async throws -> SupervisorHTTPResponse {
        guard SupervisorAppRecord.validSlug(slug), request.range == nil, request.upload == nil else {
            return .error(400, "Invalid app request")
        }
        guard let runtime else { return .error(503, "App operation is not available") }
        var payload = request.body
        if !payload.isEmpty && payload.last != 0x0A {
            payload.append(0x0A)
        }
        do {
            try await runtime.writeStdin(payload, to: slug)
            return try json(["result": "ok", "data": [:] as [String: Any]])
        } catch SupervisorAppRegistryError.notFound {
            return .error(404, "App not found")
        } catch SupervisorAppRuntimeError.stdinDisabled {
            return .error(400, "App does not support stdin")
        } catch SupervisorAppRuntimeError.notRunning {
            return .error(409, "App is not running")
        } catch SupervisorAppRuntimeError.unavailable {
            return .error(503, "App runtime is unavailable")
        }
    }

    func updateSecurity(_ request: SupervisorHTTPRequest, slug: String) async throws -> SupervisorHTTPResponse {
        guard SupervisorAppRecord.validSlug(slug), validPost(request),
            let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
            Set(body.keys) == ["protected"],
            let protected = Self.requestBoolean("protected", in: body)
        else {
            return .error(400, "Invalid app security request")
        }
        guard let runtime else { return .error(503, "App runtime is unavailable") }
        try await runtime.setProtected(protected, for: slug)
        return try json(["result": "ok", "data": [:] as [String: Any]])
    }

    func updateSystemOptions(
        _ request: SupervisorHTTPRequest,
        slug: String
    ) async throws -> SupervisorHTTPResponse {
        guard SupervisorAppRecord.validSlug(slug), validPost(request),
            let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
            !body.isEmpty,
            Set(body.keys).isSubset(of: ["system_managed", "system_managed_config_entry"])
        else {
            return .error(400, "Invalid app system options request")
        }
        guard let runtime else { return .error(503, "App runtime is unavailable") }
        guard let existing = try await runtime.registry.get(slug) else {
            return .error(404, "App not found")
        }
        let systemManaged: Bool
        if body["system_managed"] != nil {
            guard let parsed = Self.requestBoolean("system_managed", in: body) else {
                return .error(400, "Invalid app system options request")
            }
            systemManaged = parsed
        } else {
            systemManaged = existing.systemManaged
        }
        let configEntry: String?
        if let rawEntry = body["system_managed_config_entry"] {
            if rawEntry is NSNull {
                configEntry = nil
            } else if let text = rawEntry as? String, !text.isEmpty, text.utf8.count <= 256,
                !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            {
                configEntry = text
            } else {
                return .error(400, "Invalid app system options request")
            }
        } else {
            configEntry = systemManaged ? existing.systemManagedConfigEntry : nil
        }
        guard systemManaged || configEntry == nil else {
            return .error(400, "system_managed_config_entry requires system_managed to be enabled")
        }
        try await runtime.setSystemOptions(systemManaged: systemManaged, configEntry: configEntry, for: slug)
        return try json(["result": "ok", "data": [:] as [String: Any]])
    }

    func validateOptions(_ request: SupervisorHTTPRequest, slug: String) async throws -> SupervisorHTTPResponse {
        guard SupervisorAppRecord.validSlug(slug), validPost(request) else {
            return .error(400, "Invalid app request")
        }
        guard let runtime else { return .error(503, "App runtime is unavailable") }
        guard let record = try await runtime.registry.get(slug) else { return .error(404, "App not found") }
        let submitted: [String: Any]
        if request.body.isEmpty {
            submitted = [:]
        } else if let parsed = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
            submitted = parsed
        } else {
            return .error(400, "Invalid app request")
        }
        guard let schema = try await optionsSchema(for: record) else {
            return try json(["result": "ok", "data": ["valid": true, "message": "", "pwned": false]])
        }
        let options: [String: Any]
        if submitted.isEmpty {
            guard let saved = try JSONSerialization.jsonObject(with: record.options) as? [String: Any] else {
                throw SupervisorAppRegistryError.invalidRecord
            }
            options = saved
        } else {
            options = submitted
        }
        let resolver = secretResolver()
        do {
            let validated = try SupervisorAppOptions.validate(options, schema: schema, resolveSecret: resolver)
            let pwned: Bool
            if await isPwnedEnabled?() ?? false {
                let passwords = SupervisorAppOptions.passwordValues(
                    in: validated, schema: schema, resolveSecret: resolver
                )
                pwned = await SupervisorPwnedCheck.isPwned(passwords, lookup: pwnedLookup)
            } else {
                pwned = false
            }
            return try json(["result": "ok", "data": ["valid": true, "message": "", "pwned": pwned]])
        } catch let error as SupervisorAppOptionsError {
            guard case .unsupported = error else {
                return try json([
                    "result": "ok",
                    "data": [
                        "valid": false, "message": error.localizedDescription, "pwned": false,
                    ],
                ])
            }
            return .error(400, "The app options schema uses an unsupported type.")
        }
    }

    func secretResolver() -> SupervisorAppOptions.SecretResolver? {
        guard let sharedDirectory else { return nil }
        let secrets = SupervisorAppOptions.loadSecrets(from: sharedDirectory)
        return { secrets[$0] }
    }

    func updateApp(_ slug: String) async throws {
        guard let runtime, let appJobs else { throw SupervisorAppRuntimeError.unavailable }
        guard let existing = try await runtime.registry.get(slug) else {
            throw SupervisorAppRegistryError.notFound
        }
        guard let app = try await loadApps().first(where: { $0.slug == slug }) else {
            throw SupervisorAppRegistryError.notFound
        }
        let latest = (app.config["version"] as? String) ?? existing.version
        guard latest != existing.version else { return }
        let definition = try SupervisorAppDefinition(
            slug: app.slug, configuration: app.config, sourceDirectory: app.root
        )
        let notifyPanel = self.notifyPanel
        let (_, task) = try await appJobs.start(.appUpdate, slug: slug) {
            try await runtime.update(definition)
            if let previous = existing.ingress, previous.panel {
                let updated = try await runtime.registry.get(slug)?.ingress
                if updated != previous {
                    guard let notifyPanel else { throw SupervisorAppRuntimeError.unavailable }
                    try await notifyPanel(slug, false)
                    if updated?.panel == true { try await notifyPanel(slug, true) }
                }
            }
        }
        _ = try await task.value
    }

}
