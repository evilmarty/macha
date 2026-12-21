import Foundation
import XCTest

@testable import MachaCore

final class SupervisorMultipartDecoderTests: XCTestCase {
    func testStreamsSinglePartAcrossEveryChunkSize() throws {
        let payload = Data("before\r\n--syntheticXafter\r\ninside".utf8)
        let body =
            Data(
                "--synthetic\r\nContent-Type: application/octet-stream\r\nContent-Disposition: form-data; name=\"section-0\"\r\n\r\n"
                    .utf8)
            + payload + Data("\r\n--synthetic--\r\n".utf8)
        for size in 1...body.count {
            var decoder = try SupervisorMultipartDecoder(boundary: "synthetic", maximumArchiveBytes: 1024)
            var output = Data()
            for offset in stride(from: 0, to: body.count, by: size) {
                let end = min(offset + size, body.count)
                for chunk in try decoder.append(body.subdata(in: offset..<end)) { output.append(chunk) }
            }
            for chunk in try decoder.finish() { output.append(chunk) }
            XCTAssertEqual(output, payload, "chunk size \(size)")
        }
    }

    func testRejectsOversizeTruncatedAndMultipleParts() throws {
        let header = "--b\r\nContent-Disposition: form-data; name=\"section-0\"\r\n\r\n"
        var oversized = try SupervisorMultipartDecoder(boundary: "b", maximumArchiveBytes: 3)
        XCTAssertThrowsError(try oversized.append(Data((header + "abcd\r\n--b--\r\n").utf8)))
        var truncated = try SupervisorMultipartDecoder(boundary: "b", maximumArchiveBytes: 20)
        _ = try truncated.append(Data((header + "data\r\n--b--").utf8))
        XCTAssertThrowsError(try truncated.finish())
        var multiple = try SupervisorMultipartDecoder(boundary: "b", maximumArchiveBytes: 20)
        XCTAssertThrowsError(try multiple.append(Data((header + "data\r\n--b\r\n").utf8)))
    }

    func testRejectsInvalidBoundaryAndUnsafeHeaders() throws {
        for boundary in ["", "bad\r\nboundary", String(repeating: "a", count: 71)] {
            XCTAssertThrowsError(try SupervisorMultipartDecoder(boundary: boundary, maximumArchiveBytes: 20))
        }
        for header in [
            "Content-Disposition: form-data; filename=\"name=foo\"",
            "Content-Disposition: form-data; name=\"x\"\r\nContent-Transfer-Encoding: base64",
            "Content-Disposition: form-data; name=\"x\"\r\nContent-Disposition: form-data; name=\"y\"",
        ] {
            var decoder = try SupervisorMultipartDecoder(boundary: "b", maximumArchiveBytes: 20)
            XCTAssertThrowsError(try decoder.append(Data("--b\r\n\(header)\r\n\r\na\r\n--b--\r\n".utf8)))
        }
    }
}
