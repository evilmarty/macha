import Foundation
import XCTest

@testable import MachaCore

final class BackupGzipReaderTests: XCTestCase {
    private let fixture =
        "H4sIAAAAAAAA/+3UQQ6CMBCFYdaeghMgRcrC2zSCgiltQjHGGO9uZScxYSEUE/9vM929SV6mperVNlpW6hV5PkxvPD+8i0LuolguvNfg4nrV+cgQWT+ofPV/sObYnC6d6htrkptq9awZk/0L+d6/yPJURnGQTv68/7rS2u7jq+10uVl7GQRX27ZSzjX+CkyfnJ0182dM///Z6P6FFBn3H8L9sfYGAAAAAAAAAAAAAADgW0+Kv3tJACgAAA=="

    private func expand(_ data: Data, limit: Int64) throws -> Data {
        var position = 0
        let reader = try BackupGzipReader(limit: limit) {
            guard position < data.count else { return nil }
            let end = min(position + 11, data.count)
            defer { position = end }
            return data.subdata(in: position..<end)
        }
        var result = Data()
        while let chunk = try reader.next() { result.append(chunk) }
        return result
    }

    func testMultipleMembersAndPadding() throws {
        let input = try XCTUnwrap(Data(base64Encoded: fixture))
        let single = try expand(input, limit: 10_240)
        XCTAssertEqual(single.count, 10_240)
        XCTAssertEqual(try expand(input + Data(repeating: 0, count: 10) + input, limit: 20_480), single + single)
    }

    func testRejectsExpansionBombCorruptionAndTruncation() throws {
        let input = try XCTUnwrap(Data(base64Encoded: fixture))
        XCTAssertThrowsError(try expand(input, limit: 10_239))
        XCTAssertThrowsError(try expand(Data(input.dropLast()), limit: 10_240))
        var corrupt = input
        corrupt[corrupt.count - 8] ^= 1
        XCTAssertThrowsError(try expand(corrupt, limit: 10_240))
        XCTAssertThrowsError(try expand(input + Data([1]), limit: 10_240))
    }
}
