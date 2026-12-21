import Darwin
import Foundation

enum SupervisorDiskUsage {
    struct VolumeUsage: Sendable, Equatable {
        let totalBytes: Int64
        let usedBytes: Int64
    }

    struct DirectoryEntry: Sendable, Equatable {
        let id: String
        let label: String
        let usedBytes: Int64
        let children: [DirectoryEntry]

        init(id: String, label: String, usedBytes: Int64, children: [DirectoryEntry] = []) {
            self.id = id
            self.label = label
            self.usedBytes = usedBytes
            self.children = children
        }

        func json() -> [String: Any] {
            var dict: [String: Any] = [
                "id": id,
                "label": label,
                "used_bytes": usedBytes,
            ]
            if !children.isEmpty {
                dict["children"] = children.map { $0.json() }
            }
            return dict
        }
    }

    static func readVolumeUsage(at url: URL) throws -> VolumeUsage {
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: url.path)
        guard let total = (attributes[.systemSize] as? NSNumber)?.int64Value,
            let free = (attributes[.systemFreeSize] as? NSNumber)?.int64Value,
            total >= 0, free >= 0
        else {
            throw POSIXError(.EIO)
        }
        return VolumeUsage(totalBytes: total, usedBytes: max(0, total - free))
    }

    static func deviceID(of url: URL) -> dev_t? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return info.st_dev
    }

    static func directoryStructure(at url: URL, maxDepth: Int) -> (usedBytes: Int64, children: [DirectoryEntry]) {
        directoryStructure(atPath: url.path, maxDepth: maxDepth)
    }

    private static func directoryStructure(atPath path: String, maxDepth: Int) -> (
        usedBytes: Int64, children: [DirectoryEntry]
    ) {
        var rootStat = stat()
        guard stat(path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return (0, [])
        }
        guard let dir = opendir(path) else {
            return (0, [])
        }
        defer { closedir(dir) }

        let rootDevice = rootStat.st_dev
        var totalSize: Int64 = 0
        var children: [DirectoryEntry] = []

        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." {
                continue
            }

            let childPath = path == "/" ? "/\(name)" : "\(path)/\(name)"
            var childStat = stat()
            guard lstat(childPath, &childStat) == 0 else {
                continue
            }

            let mode = childStat.st_mode & S_IFMT
            if mode == S_IFLNK {
                continue
            }
            if childStat.st_dev != rootDevice {
                continue
            }

            if mode != S_IFDIR {
                totalSize += Int64(max(0, childStat.st_size))
                continue
            }

            let child = directoryStructure(atPath: childPath, maxDepth: maxDepth - 1)
            if child.usedBytes > 0 {
                totalSize += child.usedBytes
                if maxDepth > 1 {
                    children.append(
                        DirectoryEntry(
                            id: name,
                            label: name,
                            usedBytes: child.usedBytes,
                            children: child.children
                        )
                    )
                }
            }
        }

        if children.count > 1 {
            children.sort { $0.id < $1.id }
        }
        return (totalSize, children)
    }
}
