import CBackupArchive
import Foundation

final class BackupGzipReader {
    enum Error: LocalizedError {
        case invalidCompression
        case expandedLimit

        var errorDescription: String? {
            switch self {
            case .invalidCompression: "The backup contains invalid compressed data."
            case .expandedLimit: "The backup exceeds the expanded size limit."
            }
        }
    }

    private let source: () throws -> Data?
    private let limit: Int64
    private var expanded: Int64 = 0
    private var stream = z_stream()
    private var input = Data()
    private var position = 0
    private var memberEnded = false
    private var sourceEnded = false

    init(limit: Int64, source: @escaping () throws -> Data?) throws {
        self.limit = limit
        self.source = source
        guard inflateInit2_(&stream, 15 + 16, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Error.invalidCompression
        }
    }

    deinit { inflateEnd(&stream) }

    func next() throws -> Data? {
        while true {
            try Task.checkCancellation()
            if memberEnded {
                while try fillInput() {
                    while position < input.count && input[position] == 0 { position += 1 }
                    if position < input.count {
                        guard inflateReset2(&stream, 15 + 16) == Z_OK else { throw Error.invalidCompression }
                        memberEnded = false
                        break
                    }
                }
                if memberEnded { return nil }
            }
            guard try fillInput() else { throw Error.invalidCompression }
            var output = [UInt8](repeating: 0, count: 64 * 1024)
            let available = input.count - position
            let status = input.withUnsafeBytes { source in
                output.withUnsafeMutableBytes { destination in
                    stream.next_in = UnsafeMutablePointer(
                        mutating: source.baseAddress!
                            .advanced(by: position).assumingMemoryBound(to: Bytef.self))
                    stream.avail_in = uInt(available)
                    stream.next_out = destination.baseAddress!.assumingMemoryBound(to: Bytef.self)
                    stream.avail_out = uInt(destination.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
            }
            let consumed = available - Int(stream.avail_in)
            let produced = output.count - Int(stream.avail_out)
            stream.next_in = nil
            stream.next_out = nil
            position += consumed
            guard status == Z_OK || status == Z_STREAM_END,
                consumed > 0 || produced > 0
            else { throw Error.invalidCompression }
            if status == Z_STREAM_END { memberEnded = true }
            guard Int64(produced) <= limit - expanded else { throw Error.expandedLimit }
            expanded += Int64(produced)
            if produced > 0 { return Data(output.prefix(produced)) }
        }
    }

    private func fillInput() throws -> Bool {
        while position == input.count && !sourceEnded {
            if let next = try source() {
                input = next
                position = 0
            } else {
                sourceEnded = true
            }
        }
        return position < input.count
    }
}
