import Containerization
import Foundation

enum SupervisorLogError: Error {
    case slowConsumer
    case invalidRange
    case staleCursor
    case changedExternally
}

struct SupervisorLogRange: Sendable {
    let cursor: String?
    let skip: Int
    let count: Int?

    static func parse(_ header: String) throws -> SupervisorLogRange {
        guard header.hasPrefix("entries=") else { throw SupervisorLogError.invalidRange }
        let parts = header.dropFirst("entries=".count).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let skip = Int(parts[1]), (-10_000...10_000).contains(skip) else {
            throw SupervisorLogError.invalidRange
        }
        let count: Int?
        if parts[2].isEmpty {
            count = nil
        } else {
            guard let parsed = Int(parts[2]), (1...10_000).contains(parsed) else {
                throw SupervisorLogError.invalidRange
            }
            count = parsed
        }
        let cursor = parts[0].isEmpty ? nil : String(parts[0])
        return SupervisorLogRange(cursor: cursor, skip: skip, count: count)
    }
}

protocol SupervisorLogSource: Sendable {
    func query(range: String?, lines: Int?, follow: Bool) throws -> SupervisorLog.Selection
}

public final class SupervisorLog: Writer, SupervisorLogSource, @unchecked Sendable {
    private let lock = NSLock()
    private let store: LogStore
    private let epoch = UUID().uuidString.lowercased()
    private var contents: Data
    private var baseOffset: UInt64 = 0
    private var subscribers: [UUID: AsyncThrowingStream<Data, Error>.Continuation] = [:]

    public convenience init(directory: URL, maxBytes: UInt64 = 1_048_576, generations: Int = 3) throws {
        try self.init(directory: directory, maxBytes: maxBytes, generations: generations, kind: .supervisor)
    }

    convenience init(directory: URL, appSlug: String, maxBytes: UInt64 = 1_048_576, generations: Int = 3) throws {
        try self.init(directory: directory, maxBytes: maxBytes, generations: generations, kind: .app(appSlug))
    }

    private init(directory: URL, maxBytes: UInt64, generations: Int, kind: LogStore.Kind) throws {
        store = try LogStore(directory: directory, maxBytes: maxBytes, generations: generations,
                             output: { _ in }, fileOutput: { _ in }, fileError: { _ in },
                             followFile: false, kind: kind)
        contents = try store.readData()
    }

    init(store: LogStore) throws {
        self.store = store
        contents = try store.readData()
    }

    public func record(_ message: String) throws {
        try write(Data("\(Date().ISO8601Format()) \(message)\n".utf8))
    }

    public func write(_ data: Data) throws {
        var overflowed: [AsyncThrowingStream<Data, Error>.Continuation] = []
        lock.lock()
        do {
            try store.write(data)
            let current = try store.readData()
            let combined = contents + data
            guard current.count <= combined.count, combined.suffix(current.count) == current else {
                throw SupervisorLogError.changedExternally
            }
            baseOffset += UInt64(combined.count - current.count)
            contents = current
            for (id, continuation) in subscribers {
                if case .dropped = continuation.yield(data) {
                    subscribers.removeValue(forKey: id)
                    overflowed.append(continuation)
                }
            }
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        for continuation in overflowed {
            continuation.finish(throwing: SupervisorLogError.slowConsumer)
        }
    }

    public func close() throws {
        try store.close()
    }

    public func read() throws -> String {
        try store.read()
    }

    func snapshot() throws -> Data {
        try store.readData()
    }

    func follow() throws -> AsyncThrowingStream<Data, Error> {
        try query(range: nil, lines: nil, follow: true).stream!
    }

    struct Selection {
        let data: Data
        let cursor: String?
        let stream: AsyncThrowingStream<Data, Error>?
    }

    func query(range: String?, lines: Int?, follow: Bool) throws -> Selection {
        lock.lock()
        defer { lock.unlock() }
        guard lines == nil || (1...10_000).contains(lines!) else {
            throw SupervisorLogError.invalidRange
        }
        let bytes = [UInt8](contents)
        var starts: [Int] = bytes.isEmpty ? [] : [0]
        for index in bytes.indices where bytes[index] == 10 && index + 1 < bytes.count {
            starts.append(index + 1)
        }
        var start: Int
        var end: Int
        var priorCursor: String?
        if let range {
            let parsed = try SupervisorLogRange.parse(range)
            let anchor: Int
            if let cursor = parsed.cursor {
                priorCursor = cursor
                let prefix = "\(epoch)."
                guard cursor.hasPrefix(prefix),
                      let position = UInt64(cursor.dropFirst(prefix.count)),
                      position >= baseOffset, position - baseOffset <= UInt64(contents.count) else {
                    throw SupervisorLogError.staleCursor
                }
                let relative = Int(position - baseOffset)
                guard let index = starts.firstIndex(of: relative) else {
                    throw SupervisorLogError.staleCursor
                }
                anchor = index
            } else {
                anchor = parsed.skip < 0 ? starts.count : 0
            }
            start = min(starts.count, max(0, anchor + parsed.skip))
            end = min(starts.count, start + (parsed.count ?? starts.count))
        } else {
            start = max(0, starts.count - (lines ?? starts.count))
            end = starts.count
        }
        if follow { end = starts.count }
        let lower = start < starts.count ? starts[start] : bytes.count
        let upper = end < starts.count ? starts[end] : bytes.count
        let snapshot = Data(bytes[lower..<upper])
        let cursor = start < starts.count ? "\(epoch).\(baseOffset + UInt64(lower))" : priorCursor
        guard follow else { return Selection(data: snapshot, cursor: cursor, stream: nil) }
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(128)
        )
        if !snapshot.isEmpty { continuation.yield(snapshot) }
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            self?.removeSubscriber(id)
        }
        return Selection(data: snapshot, cursor: cursor, stream: stream)
    }

    private func removeSubscriber(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        subscribers.removeValue(forKey: id)
    }
}
