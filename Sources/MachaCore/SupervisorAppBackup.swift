import ContainerizationArchive
import ContainerizationEXT4
import Darwin
import Foundation
import SystemPackage

enum SupervisorAppBackup {
    struct Descriptor: Sendable {
        let slug: String
        let name: String
        let version: String
        let addonJSON: Data
        let dataVolume: URL?
        let configDirectory: URL?

        init(
            slug: String,
            name: String,
            version: String,
            addonJSON: Data,
            dataVolume: URL? = nil,
            configDirectory: URL? = nil
        ) {
            self.slug = slug
            self.name = name
            self.version = version
            self.addonJSON = addonJSON
            self.dataVolume = dataVolume
            self.configDirectory = configDirectory
        }

        static func from(
            record: SupervisorAppRecord,
            name: String,
            appsDirectory: URL,
            appConfigsDirectory: URL
        ) throws -> Descriptor {
            let optionsObject = (try? JSONSerialization.jsonObject(with: record.options)) ?? [String: Any]()
            var manifest: [String: Any] = [
                "slug": record.slug,
                "name": name,
                "version": record.version,
                "options": optionsObject,
                "boot": record.boot.rawValue,
                "auto_update": record.autoUpdate,
                "watchdog": record.watchdog,
                "protected": record.protected,
                "system_managed": record.systemManaged,
                "ingress_panel": record.ingress?.panel ?? false,
            ]
            if let configEntry = record.systemManagedConfigEntry {
                manifest["system_managed_config_entry"] = configEntry
            }
            if !record.ports.isEmpty {
                var network: [String: Int] = [:]
                for port in record.ports {
                    network[port.key] = Int(port.host)
                }
                manifest["network"] = network
            }
            let addonJSON = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            let volumeURL =
                appsDirectory
                .appendingPathComponent(record.slug, isDirectory: true)
                .appendingPathComponent("data.ext4")
            let dataVolume = FileManager.default.fileExists(atPath: volumeURL.path) ? volumeURL : nil
            let configURL = appConfigsDirectory.appendingPathComponent(record.slug, isDirectory: true)
            var isDir: ObjCBool = false
            let configDirectory =
                FileManager.default.fileExists(atPath: configURL.path, isDirectory: &isDir) && isDir.boolValue
                ? configURL
                : nil
            return Descriptor(
                slug: record.slug,
                name: name,
                version: record.version,
                addonJSON: addonJSON,
                dataVolume: dataVolume,
                configDirectory: configDirectory
            )
        }
    }

    struct StagedApp: Sendable {
        let slug: String
        let name: String
        let version: String
        let directory: URL
    }

    struct RestoredManifest: Sendable {
        let slug: String
        let version: String?
        let options: Data?
        let boot: SupervisorAppBoot?
        let autoUpdate: Bool?
        let watchdog: Bool?
        let ingressPanel: Bool?
        let protected: Bool?
        let systemManaged: Bool?
        let systemManagedConfigEntry: String?
        let network: [SupervisorAppPort]?
    }

    static func stage(_ descriptor: Descriptor, into parent: URL) throws -> StagedApp {
        guard SupervisorAppRecord.validSlug(descriptor.slug) else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        let appDir = parent.appendingPathComponent(descriptor.slug, isDirectory: true)
        try FileManager.default.createDirectory(
            at: appDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let manifestURL = appDir.appendingPathComponent("addon.json")
        try descriptor.addonJSON.write(to: manifestURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)

        let dataDir = appDir.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        if let volume = descriptor.dataVolume, FileManager.default.fileExists(atPath: volume.path) {
            let exportTar = parent.appendingPathComponent(".\(descriptor.slug)-\(UUID().uuidString.lowercased()).tar")
            defer { try? FileManager.default.removeItem(at: exportTar) }
            let reader = try EXT4.EXT4Reader(blockDevice: FilePath(volume.path))
            try reader.export(archive: FilePath(exportTar.path))
            let archiveReader = try ArchiveReader(format: .paxRestricted, filter: .none, file: exportTar)
            _ = try archiveReader.extractContents(to: dataDir)
            // Remove lost+found if exported by ext4 reader so backups stay clean.
            let lostFound = dataDir.appendingPathComponent("lost+found", isDirectory: true)
            if FileManager.default.fileExists(atPath: lostFound.path) {
                try? FileManager.default.removeItem(at: lostFound)
            }
        }

        if let configDirectory = descriptor.configDirectory {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: configDirectory.path, isDirectory: &isDir), isDir.boolValue {
                let stagedConfig = appDir.appendingPathComponent("config", isDirectory: true)
                try FileManager.default.copyItem(at: configDirectory, to: stagedConfig)
            }
        }

        return StagedApp(
            slug: descriptor.slug,
            name: descriptor.name,
            version: descriptor.version,
            directory: appDir
        )
    }

    static func parseManifest(from data: Data, expectedSlug: String) throws -> RestoredManifest {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        if let slug = object["slug"] as? String, slug != expectedSlug {
            throw SupervisorAppRegistryError.invalidRecord
        }
        let optionsData: Data?
        if let options = object["options"] as? [String: Any] {
            optionsData = try JSONSerialization.data(withJSONObject: options, options: [.sortedKeys])
        } else {
            optionsData = nil
        }
        let boot = (object["boot"] as? String).flatMap(SupervisorAppBoot.init(rawValue:))
        let network: [SupervisorAppPort]?
        if let rawNetwork = object["network"] as? [String: Any] {
            var parsed: [SupervisorAppPort] = []
            for (key, value) in rawNetwork {
                let parts = key.split(separator: "/")
                guard parts.count == 2,
                    let guest = UInt16(parts[0]),
                    let transport = SupervisorAppPort.Transport(rawValue: String(parts[1]))
                else { continue }
                if let hostInt = value as? Int, hostInt > 0, hostInt <= Int(UInt16.max) {
                    parsed.append(SupervisorAppPort(host: UInt16(hostInt), guest: guest, transport: transport))
                }
            }
            network = parsed
        } else {
            network = nil
        }
        return RestoredManifest(
            slug: expectedSlug,
            version: object["version"] as? String,
            options: optionsData,
            boot: boot,
            autoUpdate: object["auto_update"] as? Bool,
            watchdog: object["watchdog"] as? Bool,
            ingressPanel: object["ingress_panel"] as? Bool,
            protected: object["protected"] as? Bool,
            systemManaged: object["system_managed"] as? Bool,
            systemManagedConfigEntry: object["system_managed_config_entry"] as? String,
            network: network
        )
    }

    static func applyRestoredApp(
        slug: String,
        extractedDirectory: URL,
        appsDirectory: URL,
        appConfigsDirectory: URL,
        registry: SupervisorAppRegistry?
    ) async throws {
        guard SupervisorAppRecord.validSlug(slug) else {
            throw SupervisorAppRegistryError.invalidRecord
        }
        let manifestURL = extractedDirectory.appendingPathComponent("addon.json")
        let manifest: RestoredManifest?
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            manifest = try parseManifest(from: Data(contentsOf: manifestURL), expectedSlug: slug)
        } else {
            manifest = nil
        }

        // Ensure app data directory exists with private permissions.
        let appDir = appsDirectory.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(
            at: appDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )

        // Restore data/ into a freshly formatted ext4 image and atomically replace data.ext4.
        let extractedData = extractedDirectory.appendingPathComponent("data", isDirectory: true)
        var isDataDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: extractedData.path, isDirectory: &isDataDir), isDataDir.boolValue {
            let tempTar = extractedDirectory.appendingPathComponent(".pack-\(UUID().uuidString.lowercased()).tar")
            defer { try? FileManager.default.removeItem(at: tempTar) }
            let writer = try ArchiveWriter(configuration: .init(format: .paxRestricted, filter: .none))
            try writer.open(file: tempTar)
            try writer.archiveDirectory(extractedData)
            try writer.finishEncoding()

            let stagedName = ".restore-\(UUID().uuidString.lowercased()).ext4"
            let stagedURL = appDir.appendingPathComponent(stagedName)
            do {
                let formatter = try EXT4.Formatter(
                    FilePath(stagedURL.path),
                    minDiskSize: 1024 * 1024 * 1024,
                    journal: .init(defaultMode: .ordered)
                )
                try await formatter.unpack(source: tempTar, format: .paxRestricted, compression: .none)
                try formatter.close()
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stagedURL.path)

                let parentFD = open(appDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard parentFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                defer { close(parentFD) }
                guard renameat(parentFD, stagedName, parentFD, "data.ext4") == 0,
                    fsync(parentFD) == 0
                else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } catch {
                try? FileManager.default.removeItem(at: stagedURL)
                throw error
            }
        }

        // Restore public config/ into app_configs/<slug> via atomic swap.
        let extractedConfig = extractedDirectory.appendingPathComponent("config", isDirectory: true)
        var isConfigDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: extractedConfig.path, isDirectory: &isConfigDir),
            isConfigDir.boolValue
        {
            try FileManager.default.createDirectory(
                at: appConfigsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let targetConfig = appConfigsDirectory.appendingPathComponent(slug, isDirectory: true)
            let stagingName = ".restore-\(slug)-\(UUID().uuidString.lowercased())"
            let stagingURL = appConfigsDirectory.appendingPathComponent(stagingName, isDirectory: true)
            do {
                try FileManager.default.copyItem(at: extractedConfig, to: stagingURL)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagingURL.path)
                if !FileManager.default.fileExists(atPath: targetConfig.path) {
                    try FileManager.default.createDirectory(
                        at: targetConfig, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                    )
                }
                guard renamex_np(stagingURL.path, targetConfig.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                try? FileManager.default.removeItem(at: stagingURL)
            } catch {
                try? FileManager.default.removeItem(at: stagingURL)
                throw error
            }
        }

        // Apply restored options/configuration to registry and options.json if present.
        if let manifest {
            if let options = manifest.options {
                let optionsURL = appDir.appendingPathComponent("options.json")
                try options.write(to: optionsURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: optionsURL.path)
            }
            if let registry, let existing = try await registry.get(slug) {
                let panel = existing.ingress != nil ? manifest.ingressPanel : nil
                let boot = (existing.bootConfig == .manualOnly && manifest.boot == .auto) ? nil : manifest.boot
                try await registry.configure(
                    slug,
                    options: manifest.options,
                    panel: panel,
                    boot: boot,
                    autoUpdate: manifest.autoUpdate,
                    watchdog: manifest.watchdog,
                    ports: existing.ports.isEmpty ? nil : manifest.network
                )
                if let protected = manifest.protected {
                    try await registry.setProtected(protected, for: slug)
                }
                if let systemManaged = manifest.systemManaged {
                    try await registry.setSystemOptions(
                        systemManaged: systemManaged,
                        configEntry: manifest.systemManagedConfigEntry,
                        for: slug
                    )
                }
            }
        }
    }
}
