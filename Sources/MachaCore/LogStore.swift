import Containerization
import Foundation

public final class LogStore: Writer, @unchecked Sendable {
    enum Kind {
        case core, supervisor
        case app(String)
    }

    private let lock = NSLock()
    private let directory: URL
    private let kind: Kind
    private let coreLogProvider: (@Sendable () -> URL)?
    public var coreLogURL: URL? { coreLogProvider?() }
    public var supervisorLogURL: URL { directory.appendingPathComponent("supervisor.log") }

    public func appLogURL(for slug: String) -> URL? {
        guard SupervisorAppRecord.validSlug(slug) else { return nil }
        return directory.appendingPathComponent("\(slug).log")
    }
    private let maxBytes: UInt64
    private let generations: Int
    private let outputLines: LogLineBuffer
    private let fileFollower: FileLogFollower?

    public convenience init(directory: URL, coreLog: URL? = nil, maxBytes: UInt64 = 1_048_576, generations: Int = 3) throws {
        try self.init(directory: directory, coreLog: coreLog, maxBytes: maxBytes, generations: generations,
                      output: UnifiedLogging.writeOutput, fileOutput: UnifiedLogging.writeHomeAssistant,
                      fileError: UnifiedLogging.reportFileError, followFile: true)
    }

    convenience init(directory: URL, maxBytes: UInt64 = 1_048_576, generations: Int = 3,
                     coreLogProvider: @escaping @Sendable () -> URL) throws {
        try self.init(directory: directory, maxBytes: maxBytes, generations: generations, output: UnifiedLogging.writeOutput,
                      fileOutput: UnifiedLogging.writeHomeAssistant,
                      fileError: UnifiedLogging.reportFileError, followFile: true,
                      coreLogProvider: coreLogProvider)
    }

    init(directory: URL, coreLog: URL? = nil, maxBytes: UInt64 = 1_048_576, generations: Int = 3,
         output: @escaping @Sendable (String) -> Void,
         fileOutput: @escaping @Sendable (String) -> Void,
         fileError: @escaping @Sendable (Error) -> Void, followFile: Bool,
         kind: Kind = .core, coreLogProvider: (@Sendable () -> URL)? = nil) throws {
        precondition(maxBytes > 0 && maxBytes <= UInt64(Int.max) && generations > 0)
        self.directory = directory
        self.kind = kind
        let provider: (@Sendable () -> URL)?
        if let coreLogProvider {
            provider = coreLogProvider
        } else if let coreLog {
            provider = { @Sendable in coreLog }
        } else {
            provider = nil
        }
        self.coreLogProvider = provider
        self.maxBytes = maxBytes
        self.generations = generations
        outputLines = LogLineBuffer(emit: output)
        fileFollower = provider.map { FileLogFollower(url: $0, emit: fileOutput, reportError: fileError) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if followFile { fileFollower?.start() }
    }

    private func path(_ generation: Int) -> URL {
        let name: String
        switch kind {
        case .core:
            name = generation == 0 ? "core.log" : "core.\(generation).log"
        case .supervisor:
            name = generation == 0 ? "supervisor.log" : "supervisor.\(generation).log"
        case .app(let slug):
            name = generation == 0 ? "\(slug).log" : "\(slug).log.\(generation)"
        }
        return directory.appendingPathComponent(name)
    }

    public func write(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        var remaining = data[...]
        while !remaining.isEmpty {
            let current = path(0)
            if !FileManager.default.fileExists(atPath: current.path) {
                let attributes: [FileAttributeKey: Any]?
                switch kind {
                case .core: attributes = nil
                case .supervisor, .app: attributes = [.posixPermissions: 0o600]
                }
                guard FileManager.default.createFile(atPath: current.path, contents: nil, attributes: attributes) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            let handle = try FileHandle(forWritingTo: current)
            let length = try handle.seekToEnd()
            if length >= maxBytes {
                try handle.close()
                let oldest = path(generations - 1)
                if FileManager.default.fileExists(atPath: oldest.path) {
                    try FileManager.default.removeItem(at: oldest)
                }
                if generations > 1 {
                    for index in stride(from: generations - 2, through: 0, by: -1) {
                        let source = path(index)
                        if FileManager.default.fileExists(atPath: source.path) {
                            try FileManager.default.moveItem(at: source, to: path(index + 1))
                        }
                    }
                }
                continue
            }
            let count = min(remaining.count, Int(maxBytes - length))
            do {
                try handle.write(contentsOf: remaining.prefix(count))
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            remaining = remaining.dropFirst(count)
        }
        outputLines.append(data)
    }

    public func close() throws {
        lock.lock()
        defer { lock.unlock() }
        outputLines.flush()
    }

    public func read() throws -> String {
        String(decoding: try readData(), as: UTF8.self)
    }

    func readData() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        var result = Data()
        for index in (0..<generations).reversed() {
            let file = path(index)
            if FileManager.default.fileExists(atPath: file.path) {
                result.append(try Data(contentsOf: file))
            }
        }
        if let coreLog = coreLogURL, FileManager.default.fileExists(atPath: coreLog.path) {
            let handle = try FileHandle(forReadingFrom: coreLog)
            do {
                let size = try handle.seekToEnd()
                try handle.seek(toOffset: size > maxBytes ? size - maxBytes : 0)
                let data = try handle.read(upToCount: Int(maxBytes)) ?? Data()
                try handle.close()
                if !data.isEmpty {
                    result.append(Data("\n--- Home Assistant ---\n".utf8))
                    result.append(data)
                }
            } catch {
                try? handle.close()
                throw error
            }
        }
        return result
    }
}
