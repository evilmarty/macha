import Foundation
import XCTest

@testable import MachaCore

@MainActor
final class SupervisorBackupImporterTests: XCTestCase {
    func testImportPublishesInspectedSlugAndRejectsDuplicate() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: child("jobs", in: directory))
        let storage = try SupervisorBackupStorage(directory: child("backups", in: directory))
        let uploads = try SupervisorUploadDirectory(directory: child("uploads", in: directory))
        let upload = try uploads.create()
        try upload.write(Data("fixture".utf8))
        try upload.seal()
        let importer = SupervisorBackupImporter(jobs: jobs, storage: storage, maxArchiveBytes: 1000) { workspace in
            let document = Data(
                """
                {"slug":"4321abcd","name":"fixture","date":"2026-01-01T00:00:00+00:00",
                 "type":"partial","compressed":true,"protected":false,"folders":["ssl"],
                 "homeassistant":{"version":"2026.12.2","exclude_database":false}}
                """.utf8)
            return try SupervisorBackupMetadataInspector.Result(
                metadata: JSONDecoder().decode(SupervisorBackupMetadata.self, from: document),
                document: document, seal: SupervisorRestorePipeline.seal(workspace, maximumBytes: 1000)
            )
        }
        let slug = try await importer.importBackup(upload, locations: [.local, .cloud], filename: "fixture.tar")
        XCTAssertEqual(slug, "4321abcd")
        let localStored = try await storage.metadata(slug: slug, location: .local)
        XCTAssertEqual(localStored.size, 7)
        let stored = try await storage.metadata(slug: slug, location: .cloud)
        XCTAssertEqual(stored.size, 7)
        do {
            _ = try await importer.importBackup(upload, location: .cloud, filename: nil)
            XCTFail("Accepted duplicate backup")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EEXIST)
        }
        let slugs = try await storage.slugs(location: .cloud)
        XCTAssertEqual(slugs, [slug])
        let pending = try await jobs.pendingNotifications()
        XCTAssertTrue(pending.isEmpty)
        let next = try await jobs.start(.backup)
        _ = try await jobs.fail(next.id, message: "Finished test.")
    }

    func testFailedInspectionCleansWorkspaceAndReleasesJob() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: child("jobs", in: directory))
        let backups = try child("backups", in: directory)
        let storage = try SupervisorBackupStorage(directory: backups)
        let uploads = try SupervisorUploadDirectory(directory: child("uploads", in: directory))
        let upload = try uploads.create()
        try upload.write(Data("invalid".utf8))
        try upload.seal()
        let importer = SupervisorBackupImporter(jobs: jobs, storage: storage, maxArchiveBytes: 1000) { _ in
            throw SupervisorBackupStorageError.invalidArchive
        }
        do {
            _ = try await importer.importBackup(upload, location: .local, filename: nil)
            XCTFail("Accepted invalid archive")
        } catch SupervisorBackupStorageError.invalidArchive {}
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                atPath: backups.appendingPathComponent("work").path
            ).isEmpty)
        let next = try await jobs.start(.restore)
        _ = try await jobs.fail(next.id, message: "Finished test.")
    }

    func testInterruptedImportRequiresGuestShutdownBeforeDiscard() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: child("jobs", in: directory))
        let backups = try child("backups", in: directory)
        let storage = try SupervisorBackupStorage(directory: backups)
        let importer = SupervisorBackupImporter(jobs: jobs, storage: storage, maxArchiveBytes: 1000) { _ in
            throw SupervisorBackupStorageError.invalidArchive
        }
        let job = try await jobs.start(.importBackup)
        let workspace = try await storage.createWorkspace(job: job.id, slug: "abcd1234")
        try await jobs.requireRecovery(job.id)
        do {
            try await importer.recoverInterrupted(guestsStopped: false)
            XCTFail("Recovered without confirming guest shutdown")
        } catch SupervisorJobError.recoveryRequired {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.path))
        try await importer.recoverInterrupted(guestsStopped: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path))
        let pending = try await jobs.pendingNotifications()
        XCTAssertTrue(pending.isEmpty)
        let next = try await jobs.start(.backup)
        _ = try await jobs.fail(next.id, message: "Finished test.")
    }

    func testUncertainHelperShutdownBlocksOtherJobsAndPreservesWorkspace() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: child("jobs", in: directory))
        let backups = try child("backups", in: directory)
        let storage = try SupervisorBackupStorage(directory: backups)
        let uploads = try SupervisorUploadDirectory(directory: child("uploads", in: directory))
        let upload = try uploads.create()
        try upload.write(Data("fixture".utf8))
        try upload.seal()
        let importer = SupervisorBackupImporter(jobs: jobs, storage: storage, maxArchiveBytes: 1000) { _ in
            throw SupervisorRestorePipeline.Error.recoveryRequired("Recovery required.")
        }
        do {
            _ = try await importer.importBackup(upload, location: .local, filename: nil)
            XCTFail("Accepted an unverified helper shutdown")
        } catch SupervisorJobError.recoveryRequired {}
        let interrupted = try await jobs.interrupted()
        XCTAssertEqual(interrupted?.kind, .importBackup)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                atPath: backups.appendingPathComponent("work").path
            ).count, 1)
        do {
            _ = try await jobs.start(.restore)
            XCTFail("Started another job while recovery was required")
        } catch SupervisorJobError.recoveryRequired {}
    }

    func testInterruptedImportBeforeWorkspaceCreationCanBeFailed() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: child("jobs", in: directory))
        let storage = try SupervisorBackupStorage(directory: child("backups", in: directory))
        let importer = SupervisorBackupImporter(jobs: jobs, storage: storage, maxArchiveBytes: 1000) { _ in
            throw SupervisorBackupStorageError.invalidArchive
        }
        let job = try await jobs.start(.importBackup)
        try await jobs.requireRecovery(job.id)
        try await importer.recoverInterrupted(guestsStopped: true)
        let result = try await jobs.get(job.id)
        XCTAssertEqual(result?.state, .failed)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func child(_ name: String, in directory: URL) throws -> URL {
        let result = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: result, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return result
    }
}
