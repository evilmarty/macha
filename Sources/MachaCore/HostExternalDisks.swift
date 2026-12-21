import CoreFoundation
import DiskArbitration
import Foundation

struct HostDiskPartition: Sendable, Equatable {
    let device: String
    let uuid: String
    let label: String
    let filesystem: String
    let size: Int64
    let readOnly: Bool
    let mountable: Bool
    let mountURL: URL

    var jsonRepresentation: [String: Any] {
        [
            "device": device,
            "uuid": uuid,
            "label": label,
            "filesystem": filesystem,
            "size": size,
            "read_only": readOnly,
            "mountable": mountable,
        ]
    }
}

struct HostDisk: Sendable, Equatable {
    let name: String
    let vendor: String
    let model: String
    let serial: String
    let size: Int64
    let id: String
    let devPath: String
    let connectionBus: String
    let removable: Bool
    let ejectable: Bool
    let partitions: [HostDiskPartition]

    var jsonRepresentation: [String: Any] {
        [
            "name": name,
            "vendor": vendor,
            "model": model,
            "serial": serial,
            "size": size,
            "id": id,
            "dev_path": devPath,
            "connection_bus": connectionBus,
            "removable": removable,
            "ejectable": ejectable,
            "partitions": partitions.map(\.jsonRepresentation),
        ]
    }

    func excludingClaimed(uuids claimedUUIDs: Set<String>) -> HostDisk? {
        guard !claimedUUIDs.isEmpty else {
            return partitions.isEmpty ? nil : self
        }
        let normalizedClaimed = Set(claimedUUIDs.map { $0.lowercased() })
        let remaining = partitions.filter { !normalizedClaimed.contains($0.uuid.lowercased()) }
        guard !remaining.isEmpty else { return nil }
        return HostDisk(
            name: name,
            vendor: vendor,
            model: model,
            serial: serial,
            size: size,
            id: id,
            devPath: devPath,
            connectionBus: connectionBus,
            removable: removable,
            ejectable: ejectable,
            partitions: remaining
        )
    }
}

enum MacOSExternalDiskDiscovery {
    private static let excludedProtocols: Set<String> = [
        "disk image",
        "virtual interface",
    ]

    static func discover() -> [HostDisk] {
        let resourceKeys: [URLResourceKey] = [
            .volumeIsLocalKey,
            .volumeIsInternalKey,
            .volumeIsReadOnlyKey,
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeUUIDStringKey,
        ]
        guard
            let volumeURLs = FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: resourceKeys,
                options: [.skipHiddenVolumes]
            )
        else {
            return []
        }
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            return []
        }

        struct ParentMeta {
            let name: String
            let vendor: String
            let model: String
            let serial: String
            let size: Int64
            let id: String
            let devPath: String
            let connectionBus: String
            let removable: Bool
            let ejectable: Bool
        }

        var parents: [String: ParentMeta] = [:]
        var partitionsByParent: [String: [HostDiskPartition]] = [:]

        for url in volumeURLs {
            let standardized = url.standardizedFileURL
            if standardized.path == "/" { continue }

            guard let values = try? standardized.resourceValues(forKeys: Set(resourceKeys)),
                values.volumeIsLocal == true,
                values.volumeIsInternal == false
            else {
                continue
            }

            guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, standardized as CFURL),
                let description = DADiskCopyDescription(disk) as? [String: Any]
            else {
                continue
            }

            if (description[kDADiskDescriptionDeviceInternalKey as String] as? Bool) == true {
                continue
            }
            if (description[kDADiskDescriptionVolumeNetworkKey as String] as? Bool) == true {
                continue
            }

            let deviceProtocol = trimmedString(description[kDADiskDescriptionDeviceProtocolKey as String])
            if excludedProtocols.contains(deviceProtocol.lowercased()) {
                continue
            }

            guard let bsdName = nonEmptyString(description[kDADiskDescriptionMediaBSDNameKey as String]) else {
                continue
            }
            let devicePath = "/dev/\(bsdName)"

            guard let rawUUID = volumeUUID(from: description) ?? values.volumeUUIDString,
                !rawUUID.isEmpty
            else {
                continue
            }
            let uuid = rawUUID.lowercased()

            let label =
                nonEmptyString(description[kDADiskDescriptionVolumeNameKey as String])
                ?? values.volumeName
                ?? standardized.lastPathComponent
            let filesystem = (nonEmptyString(description[kDADiskDescriptionVolumeKindKey as String]) ?? "unknown")
                .lowercased()
            let partitionSize =
                int64Value(description[kDADiskDescriptionMediaSizeKey as String])
                ?? values.volumeTotalCapacity.map(Int64.init)
                ?? 0
            let mediaWritable = description[kDADiskDescriptionMediaWritableKey as String] as? Bool
            let readOnly = (values.volumeIsReadOnly == true) || (mediaWritable == false)

            let wholeBSDName = wholeDiskBSDName(from: bsdName)
            let wholeDevPath = "/dev/\(wholeBSDName)"

            if parents[wholeDevPath] == nil {
                let wholeDescription: [String: Any]
                if let wholeDisk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, wholeBSDName),
                    let desc = DADiskCopyDescription(wholeDisk) as? [String: Any]
                {
                    wholeDescription = desc
                } else {
                    wholeDescription = description
                }

                let vendor = trimmedString(
                    wholeDescription[kDADiskDescriptionDeviceVendorKey as String]
                        ?? description[kDADiskDescriptionDeviceVendorKey as String]
                )
                let model = trimmedString(
                    wholeDescription[kDADiskDescriptionDeviceModelKey as String]
                        ?? description[kDADiskDescriptionDeviceModelKey as String]
                )
                let serial = trimmedString(
                    wholeDescription[kDADiskDescriptionDeviceRevisionKey as String]
                )
                let wholeSize =
                    int64Value(wholeDescription[kDADiskDescriptionMediaSizeKey as String])
                    ?? partitionSize
                let bus = normalizedConnectionBus(
                    trimmedString(
                        wholeDescription[kDADiskDescriptionDeviceProtocolKey as String]
                            ?? description[kDADiskDescriptionDeviceProtocolKey as String]
                    )
                )
                let removable =
                    (wholeDescription[kDADiskDescriptionMediaRemovableKey as String] as? Bool)
                    ?? (description[kDADiskDescriptionMediaRemovableKey as String] as? Bool)
                    ?? true
                let ejectable =
                    (wholeDescription[kDADiskDescriptionMediaEjectableKey as String] as? Bool)
                    ?? (description[kDADiskDescriptionMediaEjectableKey as String] as? Bool)
                    ?? removable
                let displayName = [vendor, model].filter { !$0.isEmpty }.joined(separator: " ")
                let diskName = displayName.isEmpty ? wholeDevPath : displayName
                let diskID =
                    nonEmptyString(wholeDescription[kDADiskDescriptionMediaUUIDKey as String])
                    ?? wholeDevPath

                parents[wholeDevPath] = ParentMeta(
                    name: diskName,
                    vendor: vendor,
                    model: model,
                    serial: serial,
                    size: wholeSize,
                    id: diskID,
                    devPath: wholeDevPath,
                    connectionBus: bus,
                    removable: removable,
                    ejectable: ejectable
                )
            }

            let partition = HostDiskPartition(
                device: devicePath,
                uuid: uuid,
                label: label,
                filesystem: filesystem,
                size: partitionSize,
                readOnly: readOnly,
                mountable: true,
                mountURL: standardized
            )
            partitionsByParent[wholeDevPath, default: []].append(partition)
        }

        return parents.keys.sorted().compactMap { key -> HostDisk? in
            guard let parent = parents[key],
                let partitions = partitionsByParent[key],
                !partitions.isEmpty
            else {
                return nil
            }
            let sortedPartitions = partitions.sorted { $0.device < $1.device }
            return HostDisk(
                name: parent.name,
                vendor: parent.vendor,
                model: parent.model,
                serial: parent.serial,
                size: parent.size,
                id: parent.id,
                devPath: parent.devPath,
                connectionBus: parent.connectionBus,
                removable: parent.removable,
                ejectable: parent.ejectable,
                partitions: sortedPartitions
            )
        }
    }

    static func wholeDiskBSDName(from bsdName: String) -> String {
        guard bsdName.hasPrefix("disk") else { return bsdName }
        let afterPrefix = bsdName.dropFirst(4)
        let digits = afterPrefix.prefix { $0.isNumber }
        guard !digits.isEmpty else { return bsdName }
        return "disk\(digits)"
    }

    static func normalizedConnectionBus(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "usb": return "usb"
        case "thunderbolt": return "thunderbolt"
        case "sata": return "sata"
        case "nvme", "pci-express", "pcie": return "pci"
        case "secure digital", "sd": return "sdio"
        case "firewire": return "ieee1394"
        default: return lower
        }
    }

    private static func volumeUUID(from description: [String: Any]) -> String? {
        guard let value = description[kDADiskDescriptionVolumeUUIDKey as String] else {
            return nil
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let cfValue = value as CFTypeRef
        if CFGetTypeID(cfValue) == CFUUIDGetTypeID() {
            let cfUUID = unsafeDowncast(cfValue, to: CFUUID.self)
            return CFUUIDCreateString(kCFAllocatorDefault, cfUUID) as String?
        }
        return nil
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        let trimmed = trimmedString(value)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func trimmedString(_ value: Any?) -> String {
        guard let string = value as? String else { return "" }
        return string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber {
            return number.int64Value
        }
        return nil
    }
}
