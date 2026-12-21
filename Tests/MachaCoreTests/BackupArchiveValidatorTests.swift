import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import MachaCore

final class BackupArchiveValidatorTests: XCTestCase {
    private let compressed =
        "H4sIAAAAAAAA/+3UQQ6CMBCFYdaeghMgRcrC2zSCgiltQjHGGO9uZScxYSEUE/9vM929SV6mperVNlpW6hV5PkxvPD+8i0LuolguvNfg4nrV+cgQWT+ofPV/sObYnC6d6htrkptq9awZk/0L+d6/yPJURnGQTv68/7rS2u7jq+10uVl7GQRX27ZSzjX+CkyfnJ0182dM///Z6P6FFBn3H8L9sfYGAAAAAAAAAAAAAADgW0+Kv3tJACgAAA=="
    private let encrypted = [
        "AAECAwQFBgcICQoLDA0ODxb/iqQEAHrfNSLn0Q9X71hkqwBgD+Y5MrFjHRSP31gp/I3sCQLtcWsXCEvO8umMZydRSFGlku2/60HHdGuBIMJ6Z5S8XRdrvrGOG4vlJcaPrjUd1stFwISF06nhCQtL12slAkSx5Dzw4P42JQ5sBYJQjzELCY/bnIyBt1QjLyFlZ/6vIDvPd9Axsc1muePvu83/P+s2BwVK4Vd/oNMgkGtO4l/oLz9LbIt8OFM9bFT2K4O+kc1qg52A+VoPvNVRCw==",
        "U2VjdXJlVGFyAgAAAAAAAAAAAAAAAAC7AAAAAAAAAABHxr23PCP/aMx7918Fs46ljwL228arQw3T9yBAZD4eetGlYJxvp9EKaU3M7tIvP4C7B0KC2RxR0MEDrRhLf7G97uvA6+D5o7ZcxvvoKt2cIoXIRVvJg0oKWxr4lk8wX4tScsJ1DNtcdLnPH5L8IkS8zR6dhBvoKxY5WsMwSp+bptSfVXyQmemHUucMxrDviEJ5zfLxGC6HrAnGQIHoJ8WPnmSc0DRWB1T+rjj5v7+cZscVLDqWPUsjCR5RAdm1Kk5EobqOVcyIHJGBeXyXzZRH",
        "U2VjdXJlVGFyAwAAAAAAAAAAAAAAAAC7AAAAAAAAAAAPelnuLQLJ3riWuAsVBHKWOwRB1n9YKJrPRHeOjQSdRbxsLHdmxENu+jYYmtly0LkLhhfKpsDktdIWJPPh2pBT8nRcWaZlmQqVir1ApDU9U9ntGRZp0cZSOYZaAG/dNTpp59h1iBk3eRYk+zJrEH765z4DeSHeb1FAIHZaSzxp1/H69LRU+msU2kp+2Y0AGBXYy0+j3tUIqj4DxcXgDEBPWwRr/vGX5rhwRlfOQSoHievW7odCQp9Jf1giJ3iHoe0T2vZDf1ve5JEU3r1G2Y7sRibs19jb6bH5tQy9cbkUM+O1sUQwkBTnzKJ++9LXThtEdR7fFkweKKNbGgEy7FcG4gegrny23tercKBDPyeXki+SkDLoJraSHB23+bifWdeRCS2DIcv3tVk010kRmh+fnaVA8Q==",
    ]

    private struct Entry {
        let name: String
        var data = Data()
        var type: UInt8 = 48
        var target = ""
    }

    private func archive(_ entries: [Entry]) -> Data {
        var result = Data()
        for entry in entries {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, _ offset: Int) {
                for (index, byte) in text.utf8.enumerated() { header[offset + index] = byte }
            }
            put(entry.name, 0)
            put("0000600\0", 100)
            put("0000000\0", 108)
            put("0000000\0", 116)
            put(String(format: "%011o", entry.data.count) + "\0", 124)
            put("00000000000\0", 136)
            put("        ", 148)
            header[156] = entry.type
            put(entry.target, 157)
            put("ustar\0", 257)
            put("00", 263)
            put(String(format: "%06o", header.reduce(0) { $0 + Int($1) }) + "\0 ", 148)
            result.append(contentsOf: header)
            result.append(entry.data)
            result.append(Data(repeating: 0, count: (512 - entry.data.count % 512) % 512))
        }
        result.append(Data(repeating: 0, count: 1024))
        return result
    }

    private func validate(
        _ inner: Data, compressed: Bool = false, protected: Bool = false,
        password: String? = nil, maxEntries: Int = 100, maxBytes: Int64 = 10_000,
        version: String = "2026.12.2", ssl: Data? = nil
    ) throws -> BackupArchiveValidator.Result {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadata = Data(
            """
            {"version":2,"type":"partial","slug":"abcd1234","name":"Fixture","date":"2026-01-02",\
            "compressed":\(compressed),"protected":\(protected),"homeassistant":{"version":"\(version)"},\
            "folders":\(ssl == nil ? "[]" : "[\"ssl\"]")}
            """.utf8)
        let suffix = compressed ? ".tar.gz" : ".tar"
        var entries = [Entry(name: "backup.json", data: metadata), Entry(name: "homeassistant" + suffix, data: inner)]
        if let ssl { entries.append(Entry(name: "ssl" + suffix, data: ssl)) }
        let outer = archive(entries)
        let url = directory.appendingPathComponent("archive.tar")
        try outer.write(to: url)
        XCTAssertEqual(chmod(url.path, 0o600), 0)
        let seal = try SupervisorRestorePipeline.seal(directory, maximumBytes: 2_000_000)
        return try BackupArchiveValidator.validate(
            workspace: directory, seal: seal, password: password,
            maxEntries: maxEntries, maxBytes: maxBytes,
            currentCoreVersion: "2026.12.2")
    }

    func testReadsCompressedAndEncryptedUpstreamFixtures() throws {
        let plain = try XCTUnwrap(Data(base64Encoded: compressed))
        XCTAssertEqual(try validate(plain, compressed: true).size, 15)
        for fixture in encrypted {
            let data = try XCTUnwrap(Data(base64Encoded: fixture))
            let result = try validate(data, compressed: true, protected: true, password: "test-密碼")
            XCTAssertEqual(result.slug, "abcd1234")
            XCTAssertEqual(result.size, 15)
            XCTAssertThrowsError(try validate(data, compressed: true, protected: true, password: "wrong"))
            XCTAssertThrowsError(
                try validate(
                    Data(data.dropLast()), compressed: true,
                    protected: true, password: "test-密碼"))
        }
        XCTAssertThrowsError(try validate(Data(plain.dropLast()), compressed: true))
    }

    func testRejectsUnsafePathsAndLinks() throws {
        let directory = Entry(name: "data", type: 53)
        for name in [
            "../escape", "/absolute", "data/../escape", "data/.HA_RESTORE",
            "data/.HA_RESTORE_RESULT", "unexpected/file",
        ] {
            XCTAssertThrowsError(try validate(archive([directory, Entry(name: name, data: Data("x".utf8))])), name)
        }
        for pair in [
            ("data/A", "data/a"), ("data/é", "data/e\u{301}"), ("data/В", "data/ᲀ"),
            ("data/\u{a7ce}", "data/\u{a7cf}"), ("data/\u{16ea0}", "data/\u{16ebb}"),
            ("data/a\u{1acf}\u{1add}", "data/a\u{1add}\u{1acf}"),
        ] {
            XCTAssertThrowsError(try validate(archive([directory, Entry(name: pair.0), Entry(name: pair.1)])))
        }
        for target in ["/etc/passwd", "../../outside", "missing"] {
            XCTAssertThrowsError(
                try validate(archive([directory, Entry(name: "data/link", type: 50, target: target)])))
        }
        XCTAssertThrowsError(
            try validate(
                archive([
                    directory, Entry(name: "data/file"),
                    Entry(name: "data/link", type: 49, target: "data/file"),
                ])))
        XCTAssertThrowsError(
            try validate(
                archive([
                    directory, Entry(name: "data/file"),
                    Entry(name: "data/link", type: 50, target: "file"),
                    Entry(name: "data/link/child"),
                ])))
        let attribute = " path=data/.HA_RESTORE\n"
        let paxLength = String(attribute.utf8.count + 2).count + attribute.utf8.count
        let pax = Entry(name: "pax", data: Data("\(paxLength)\(attribute)".utf8), type: 120)
        XCTAssertThrowsError(try validate(archive([directory, pax, Entry(name: "data/benign")])))
    }

    func testLimitsMetadataAndVersion() throws {
        let entries = [Entry(name: "data", type: 53), Entry(name: "data/file", data: Data("hello".utf8))]
        let inner = archive(entries)
        XCTAssertEqual(try validate(inner).size, 5)
        XCTAssertEqual(try validate(inner, maxEntries: 2, maxBytes: 5).size, 5)
        XCTAssertThrowsError(try validate(inner, maxEntries: 1))
        XCTAssertThrowsError(try validate(inner, maxBytes: 4))
        XCTAssertThrowsError(try validate(inner, version: "2026.12.3"))
        XCTAssertThrowsError(try validate(inner, version: "2026.12-dev"))
        XCTAssertNoThrow(try validate(inner, version: "2026.12.2.dev0"))
        XCTAssertNoThrow(try validate(inner, version: "2026.12.2-beta1"))
        XCTAssertNoThrow(try validate(inner, version: "2026.12.2b1.dev3"))
        XCTAssertNoThrow(try validate(inner, version: "2026.12.2b1+local"))
        XCTAssertNoThrow(try validate(inner, version: "2026.12-rc1"))
        XCTAssertThrowsError(try validate(inner, version: "2026.12.2.post1+local"))
        XCTAssertThrowsError(try validate(inner, version: "2026.12.2.rev1+local"))
        XCTAssertThrowsError(
            try validate(archive(entries + [Entry(name: "homeassistant.json", data: Data("[]".utf8))])))
    }

    func testDatabaseSSLAndCombinedLimits() throws {
        let home = archive([
            Entry(name: "data", type: 53), Entry(name: "data/db", data: Data("db".utf8)),
            Entry(name: "data/home-assistant_v2.db", type: 50, target: "db"),
        ])
        let ssl = archive([
            Entry(name: "certificate.pem", data: Data("cert".utf8)),
            Entry(name: "current.pem", type: 50, target: "certificate.pem"),
        ])
        let result = try validate(home, ssl: ssl)
        XCTAssertTrue(result.databasePresent)
        XCTAssertTrue(result.sslPresent)
        XCTAssertEqual(result.size, 6)
        XCTAssertEqual(try validate(home, maxEntries: 5, maxBytes: 6, ssl: ssl).size, 6)
        XCTAssertThrowsError(try validate(home, maxEntries: 4, ssl: ssl))
        XCTAssertThrowsError(try validate(home, maxBytes: 5, ssl: ssl))
        let escape = archive([Entry(name: "escape", type: 50, target: "../outside")])
        XCTAssertThrowsError(try validate(home, ssl: escape))
    }

    func testRejectsLegacyEncryptedTarWithoutSecureTarHeaderMagic() throws {
        var oldTar = archive([Entry(name: "data", type: 53)])
        oldTar.replaceSubrange(257..<265, with: [UInt8](repeating: 0, count: 8))
        oldTar.replaceSubrange(148..<156, with: [UInt8](repeating: 32, count: 8))
        let checksum = oldTar.prefix(512).reduce(0) { $0 + Int($1) }
        oldTar.replaceSubrange(148..<156, with: Data((String(format: "%06o", checksum) + "\0 ").utf8))
        XCTAssertNoThrow(try validate(oldTar))
        let valid = archive([Entry(name: "data", type: 53), Entry(name: "data/file", data: Data("hello".utf8))])
        XCTAssertEqual(try validate(legacyEncrypt(valid), protected: true, password: "legacy").size, 5)
        XCTAssertThrowsError(try validate(legacyEncrypt(oldTar), protected: true, password: "legacy"))
    }

    private func legacyEncrypt(_ input: Data) -> Data {
        var hash = Data("legacy".utf8)
        for _ in 0..<100 { hash = Data(SHA256.hash(data: hash)) }
        let key = Data(hash.prefix(16))
        let salt = Data(0..<16)
        hash = key + salt
        for _ in 0..<100 { hash = Data(SHA256.hash(data: hash)) }
        let iv = Data(hash.prefix(16))
        var ciphertext = Data(count: input.count + 16)
        var length = 0
        let status = key.withUnsafeBytes { key in
            iv.withUnsafeBytes { iv in
                input.withUnsafeBytes { input in
                    ciphertext.withUnsafeMutableBytes { output in
                        CCCrypt(
                            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            key.baseAddress, key.count, iv.baseAddress, input.baseAddress, input.count,
                            output.baseAddress, output.count, &length)
                    }
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        ciphertext.count = length
        var protected = Data("SecureTar".utf8)
        protected.append(contentsOf: [2] + [UInt8](repeating: 0, count: 6))
        var size = UInt64(input.count).bigEndian
        withUnsafeBytes(of: &size) { protected.append(contentsOf: $0) }
        protected.append(contentsOf: [UInt8](repeating: 0, count: 8))
        protected.append(salt)
        protected.append(ciphertext)
        return protected
    }
}
