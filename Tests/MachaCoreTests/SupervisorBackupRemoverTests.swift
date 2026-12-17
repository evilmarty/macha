import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorBackupRemoverTests: XCTestCase {
    func testDeletesSelectedLocationAndItsWorkspace() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: child("jobs", in: directory))
        let storage = try SupervisorBackupStorage(directory: child("backups", in: directory))
        let local = try await publish(storage: storage, location: .local)
        let cloud = try await publish(storage: storage, location: .cloud)
        let remover = SupervisorBackupRemover(jobs: jobs, storage: storage)

        try await remover.remove(slug: "abcd1234", locations: [.cloud])
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))
        let localSlugs = try await storage.slugs(location: .local)
        let cloudSlugs = try await storage.slugs(location: .cloud)
        XCTAssertEqual(localSlugs, ["abcd1234"])
        XCTAssertTrue(cloudSlugs.isEmpty)
        let pending = try await jobs.pendingNotifications()
        XCTAssertTrue(pending.isEmpty)

        try await remover.remove(slug: "abcd1234", locations: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
    }

    func testRemovalRespectsRunningJobAndMissingArchiveReleasesSlot() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let jobs = try SupervisorJobs(directory: child("jobs", in: directory))
        let storage = try SupervisorBackupStorage(directory: child("backups", in: directory))
        let remover = SupervisorBackupRemover(jobs: jobs, storage: storage)
        let active = try await jobs.start(.backup)
        do {
            try await remover.remove(slug: "abcd1234", locations: nil)
            XCTFail("Deleted during a backup")
        } catch SupervisorJobError.busy {}
        _ = try await jobs.fail(active.id, message: "Finished test.")
        do {
            try await remover.remove(slug: "abcd1234", locations: nil)
            XCTFail("Deleted a missing backup")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .ENOENT)
        }
        let next = try await jobs.start(.restore)
        _ = try await jobs.fail(next.id, message: "Finished test.")
    }

    private func publish(storage: SupervisorBackupStorage, location: SupervisorBackupLocation) async throws -> URL {
        let job = UUID()
        let workspace = try await storage.createWorkspace(job: job, slug: "abcd1234", location: location)
        let archive = workspace.appendingPathComponent("output/archive.tar")
        try Data("backup".utf8).write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        try await storage.publish(job: job, slug: "abcd1234", location: location)
        return workspace
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func child(_ name: String, in directory: URL) throws -> URL {
        let result = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return result
    }
}
