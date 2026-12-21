import Darwin
import Foundation
import XCTest

@testable import MachaCore

final class BackupMetadataReaderTests: XCTestCase {
    private let metadata = Data(
        #"{"version":2,"type":"partial","slug":"abcd1234","name":"Fixture","date":"2026-01-02T03:04:05+00:00","compressed":true,"protected":true,"homeassistant":{"version":"2026.12.2"},"extra":{"a":1}}"#
            .utf8)

    private func archive(_ entries: [(String, Data)], typeflags: [Int: UInt8] = [:]) -> Data {
        var result = Data()
        for (entryIndex, (name, data)) in entries.enumerated() {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ value: String, _ offset: Int) {
                for (index, byte) in value.utf8.enumerated() { header[offset + index] = byte }
            }
            put(name, 0)
            put("0000600\0", 100)
            put("0000000\0", 108)
            put("0000000\0", 116)
            put(String(format: "%011o", data.count) + "\0", 124)
            put("00000000000\0", 136)
            put("        ", 148)
            header[156] = typeflags[entryIndex] ?? 48
            put("ustar\0", 257)
            put("00", 263)
            let checksum = header.reduce(0) { $0 + Int($1) }
            put(String(format: "%06o", checksum) + "\0 ", 148)
            result.append(contentsOf: header)
            result.append(data)
            result.append(Data(repeating: 0, count: (512 - data.count % 512) % 512))
        }
        result.append(Data(repeating: 0, count: 1024))
        return result
    }

    private func inspect(_ data: Data) throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("archive.tar")
        try data.write(to: url)
        guard chmod(url.path, 0o600) == 0 else { throw POSIXError(.EIO) }
        let seal = try SupervisorRestorePipeline.seal(directory, maximumBytes: 1024 * 1024)
        return try BackupMetadataReader.read(workspace: directory, seal: seal)
    }

    func testReadsMetadataAndDefaultsFolders() throws {
        let data = archive([("./backup.json", metadata), ("./homeassistant.tar.gz", Data("content".utf8))])
        let document = try inspect(data)
        let decoded = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document)
        XCTAssertEqual(decoded.slug, "abcd1234")
        XCTAssertEqual(decoded.folders, [])
        let uncompressed = String(decoding: metadata, as: UTF8.self)
            .replacingOccurrences(of: #""compressed":true"#, with: #""compressed":false"#)
        XCTAssertNoThrow(
            try inspect(
                archive([
                    ("backup.json", Data(uncompressed.utf8)),
                    ("homeassistant.tar", Data("content".utf8)),
                ])))
    }

    func testRejectsDuplicateKeysIncludingEscapedAndNestedKeys() throws {
        let valid = String(decoding: metadata, as: UTF8.self)
        for duplicate in [
            valid.replacingOccurrences(of: #""version":2"#, with: #""version":2,"version":2"#),
            valid.replacingOccurrences(of: #""a":1"#, with: #""a":1,"\u0061":2"#),
        ] {
            let data = archive([
                ("backup.json", Data(duplicate.utf8)),
                ("homeassistant.tar.gz", Data("content".utf8)),
            ])
            XCTAssertThrowsError(try inspect(data))
        }
    }

    func testReadsPAXHeadersAndRejectsUnsupportedEntries() throws {
        let data = archive(
            [
                ("pax", Data("13 mtime=1.5\n".utf8)),
                ("backup.json", metadata), ("homeassistant.tar.gz", Data("content".utf8)),
            ],
            typeflags: [0: 120])
        XCTAssertNoThrow(try inspect(data))
        let link = archive(
            [("backup.json", metadata), ("homeassistant.tar.gz", Data("content".utf8))],
            typeflags: [1: 50])
        XCTAssertThrowsError(try inspect(link))
    }

    func testRejectsInvalidDates() throws {
        let valid = String(decoding: metadata, as: UTF8.self)
        for date in ["2026-02-31T03:04:05+00:00", "2026-01-02junk"] {
            let invalid = valid.replacingOccurrences(of: "2026-01-02T03:04:05+00:00", with: date)
            XCTAssertThrowsError(
                try inspect(
                    archive([
                        ("backup.json", Data(invalid.utf8)),
                        ("homeassistant.tar.gz", Data("content".utf8)),
                    ])))
        }
    }

    func testAcceptsSupportedISODateVariants() throws {
        let valid = String(decoding: metadata, as: UTF8.self)
        for date in [
            "2026-01-02", "2026-01-02 03:04:05", "20260102T030405Z",
            "2026-W01-5T03:04:05.123+00:00",
        ] {
            let modified = valid.replacingOccurrences(of: "2026-01-02T03:04:05+00:00", with: date)
            XCTAssertNoThrow(
                try inspect(
                    archive([
                        ("backup.json", Data(modified.utf8)),
                        ("homeassistant.tar.gz", Data("content".utf8)),
                    ])), date)
        }
    }

    @MainActor
    func testImportUsesNativeMetadataInspection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        func child(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            return url
        }
        let jobs = try SupervisorJobs(directory: child("jobs"))
        let storage = try SupervisorBackupStorage(directory: child("backups"))
        let uploads = try SupervisorUploadDirectory(directory: child("uploads"))
        let upload = try uploads.create()
        try upload.write(archive([("backup.json", metadata), ("homeassistant.tar.gz", Data("content".utf8))]))
        try upload.seal()
        let importer = SupervisorBackupImporter(jobs: jobs, storage: storage, maxArchiveBytes: 1024 * 1024)
        let slug = try await importer.importBackup(upload, location: .local, filename: nil)
        XCTAssertEqual(slug, "abcd1234")
        let stored = try await storage.metadata(slug: slug, location: .local)
        XCTAssertEqual(try JSONDecoder().decode(SupervisorBackupMetadata.self, from: stored.document).slug, slug)

        let invalid = String(decoding: metadata, as: UTF8.self)
            .replacingOccurrences(of: #""a":1"#, with: #""a":1,"\u0061":2"#)
        let badUpload = try uploads.create()
        try badUpload.write(
            archive([
                ("backup.json", Data(invalid.utf8)),
                ("homeassistant.tar.gz", Data("content".utf8)),
            ]))
        try badUpload.seal()
        do {
            _ = try await importer.importBackup(badUpload, location: .local, filename: nil)
            XCTFail("Import accepted duplicate metadata keys")
        } catch BackupMetadataReader.Error.invalidMetadata {}
    }

    func testRejectsDuplicateMissingTruncatedAndTrailingMembers() throws {
        let entries = [("backup.json", metadata), ("homeassistant.tar.gz", Data("content".utf8))]
        XCTAssertThrowsError(try inspect(archive(entries + [entries[0]])))
        XCTAssertThrowsError(try inspect(archive([entries[0]])))
        XCTAssertThrowsError(try inspect(archive([entries[0], ("../homeassistant.tar.gz", Data("x".utf8))])))
        XCTAssertThrowsError(try inspect(archive([entries[0], ("homeassistant.tar", Data("x".utf8))])))
        XCTAssertThrowsError(try inspect(archive([entries[0], ("homeassistant.tar.gz", Data())])))
        var incomplete = archive(entries)
        incomplete.removeLast(1025)
        XCTAssertThrowsError(try inspect(incomplete))
        var trailing = archive(entries)
        trailing.append(1)
        XCTAssertThrowsError(try inspect(trailing))
    }

    func testChecksTrailingDataAfterLargeArchiveMember() throws {
        let entries = [("backup.json", metadata), ("homeassistant.tar.gz", Data(repeating: 1, count: 16_384))]
        let valid = archive(entries)
        XCTAssertNoThrow(try inspect(valid))
        var trailing = valid
        trailing.append(1)
        XCTAssertThrowsError(try inspect(trailing))
    }
}
