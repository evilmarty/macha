import Foundation
import XCTest

@testable import MachaCore

final class SecureTarWriterTests: XCTestCase {
    func testEncryptsEmptyAndChunkBoundaryStreams() throws {
        for size in [0, 1, 1_048_576, 1_048_577, 2_097_152] {
            let input = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
            var ciphertext = Data()
            let writer = try SecureTarWriter(
                password: "fixture-密碼", write: { ciphertext.append($0) },
                patchSize: { size in
                    var bigEndian = size.bigEndian
                    withUnsafeBytes(of: &bigEndian) { ciphertext.replaceSubrange(16..<24, with: $0) }
                })
            var offset = 0
            while offset < input.count {
                let end = min(input.count, offset + 65_537)
                try writer.append(input.subdata(in: offset..<end))
                offset = end
            }
            try writer.finish()
            var cursor = 0
            let reader = try SecureTarReader(size: Int64(ciphertext.count), password: "fixture-密碼") { count in
                let end = min(ciphertext.count, cursor + count)
                defer { cursor = end }
                return ciphertext.subdata(in: cursor..<end)
            }
            var decoded = Data()
            while let chunk = try reader.next() { decoded.append(chunk) }
            XCTAssertEqual(decoded, input, "size \(size)")
            XCTAssertThrowsError(try writer.finish())
        }
    }
}
