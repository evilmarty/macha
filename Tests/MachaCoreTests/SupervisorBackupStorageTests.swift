import Foundation
import XCTest
@testable import MachaCore

@MainActor
final class SupervisorBackupStorageTests: XCTestCase {
    func testLocalBackupFolderCanContainAppFilesWithoutBreakingStoredBackups() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        let job = UUID()
        let workspace = try await store.createWorkspace(job: job, slug: "abcd1234")
        let archive = workspace.appendingPathComponent("output/archive.tar")
        try Data("fixture".utf8).write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        try await store.publish(job: job, slug: "abcd1234")
        let local = directory.appendingPathComponent("local")
        try Data("app".utf8).write(to: local.appendingPathComponent("notes.txt"))
        try Data("other".utf8).write(to: local.appendingPathComponent("abcd1234-not-a-supervisor-backup.tar"))
        let slugs = try await store.slugs(location: .local)
        XCTAssertEqual(slugs, ["abcd1234"])
        let handle = try await store.openLocal(slug: "abcd1234")
        XCTAssertEqual(try handle.readToEnd(), Data("fixture".utf8))
        try handle.close()
    }

    func testCloudRetentionPreservesRecentAndLocalBackups() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        let document = Data("""
        {"slug":"4321abcd","name":"fixture","date":"2026-01-01T00:00:00+00:00",
         "type":"partial","compressed":true,"protected":false,"folders":["ssl"],
         "homeassistant":{"version":"2026.12.2","exclude_database":false}}
        """.utf8)
        let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document)
        for location in [SupervisorBackupLocation.local, .cloud] {
            let job = UUID()
            let workspace = try await store.createWorkspace(job: job, slug: "4321abcd", location: location)
            let output = workspace.appendingPathComponent("output")
            let archive = output.appendingPathComponent("archive.tar")
            try Data("fixture".utf8).write(to: archive)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
            let seal = try SupervisorRestorePipeline.seal(output, maximumBytes: 1000)
            let inspection = SupervisorBackupMetadataInspector.Result(metadata: metadata, document: document, seal: seal)
            try await store.publishInspected(job: job, provisional: "4321abcd", location: location,
                                             inspection: inspection, maxArchiveBytes: 1000)
        }
        try await store.expireCloudBackups(olderThan: Date.distantPast)
        let recent = try await store.slugs(location: .cloud)
        XCTAssertEqual(recent, ["4321abcd"])
        try await store.expireCloudBackups(olderThan: Date.distantFuture)
        let cloud = try await store.slugs(location: .cloud)
        let local = try await store.slugs(location: .local)
        XCTAssertTrue(cloud.isEmpty)
        XCTAssertEqual(local, ["4321abcd"])
    }

    func testMissingWorkspaceDoesNotHidePublishedArchive() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        let job = UUID()
        let none = try await store.recoverIfPresent(job: job)
        XCTAssertNil(none)
        let archive = directory.appendingPathComponent("local/abcd1234-\(job.uuidString.lowercased()).tar")
        try Data("orphan".utf8).write(to: archive)
        do {
            _ = try await store.recoverIfPresent(job: job)
            XCTFail("Accepted an archive without its workspace")
        } catch SupervisorBackupStorageError.invalidManifest {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
    }

    func testInspectedPublicationPersistsMetadataAndRejectsChangedArchive() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        let job = UUID()
        let workspace = try await store.createWorkspace(job: job, slug: "abcd1234", location: .cloud)
        let output = workspace.appendingPathComponent("output")
        let archive = output.appendingPathComponent("archive.tar")
        try Data("fixture".utf8).write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        let document = Data("""
        {"slug":"4321abcd","name":"fixture","date":"2026-01-01T00:00:00+00:00",
         "type":"partial","compressed":true,"protected":false,"folders":["ssl"],
         "homeassistant":{"version":"2026.12.2","exclude_database":false}}
        """.utf8)
        let metadata = try JSONDecoder().decode(SupervisorBackupMetadata.self, from: document)
        let seal = try SupervisorRestorePipeline.seal(output, maximumBytes: 1000)
        let inspection = SupervisorBackupMetadataInspector.Result(metadata: metadata, document: document, seal: seal)
        try Data("altered".utf8).write(to: archive)
        do {
            try await store.publishInspected(job: job, provisional: "abcd1234", location: .cloud,
                                             inspection: inspection, maxArchiveBytes: 1000)
            XCTFail("Published an altered archive")
        } catch SupervisorRestorePipeline.Error.changedArchive {}
        try Data("fixture".utf8).write(to: archive)
        let newSeal = try SupervisorRestorePipeline.seal(output, maximumBytes: 1000)
        let valid = SupervisorBackupMetadataInspector.Result(metadata: metadata, document: document, seal: newSeal)
        try await store.publishInspected(job: job, provisional: "abcd1234", location: .cloud,
                                         inspection: valid, maxArchiveBytes: 1000)
        let stored = try await store.metadata(slug: "4321abcd", location: .cloud)
        XCTAssertEqual(stored.document, document)
        XCTAssertEqual(stored.size, 7)
        let restoreJob = UUID()
        let restore = try await store.createWorkspace(job: restoreJob, slug: "4321abcd", location: .cloud)
        do {
            try await store.stageStoredArchive(job: restoreJob, slug: "4321abcd",
                                               location: .cloud, maxArchiveBytes: 6)
            XCTFail("Staged an archive over the limit")
        } catch SupervisorBackupStorageError.invalidArchive {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: restore.appendingPathComponent("output/archive.tar").path))
        try await store.stageStoredArchive(job: restoreJob, slug: "4321abcd",
                                           location: .cloud, maxArchiveBytes: 7)
        XCTAssertEqual(try Data(contentsOf: restore.appendingPathComponent("output/archive.tar")), Data("fixture".utf8))
    }

    func testSealedUploadIsStagedInItsOwnLocationBeforePublication() async throws {
        let directory = try makeDirectory()
        let uploads = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: uploads)
        }
        let store = try SupervisorBackupStorage(directory: directory)
        let uploadDirectory = try SupervisorUploadDirectory(directory: uploads)
        let upload = try uploadDirectory.create()
        let contents = Data(repeating: 42, count: 150_000)
        try upload.write(contents)
        try upload.seal()
        let job = UUID()
        let workspace = try await store.createWorkspace(job: job, slug: "abcd1234", location: .cloud)
        do {
            try await store.stageUpload(job: job, slug: "abcd1234", location: .local,
                                        upload: upload, maxArchiveBytes: 200_000)
            XCTFail("Accepted the wrong location")
        } catch SupervisorBackupStorageError.invalidManifest {}
        try await store.stageUpload(job: job, slug: "abcd1234", location: .cloud,
                                    upload: upload, maxArchiveBytes: 200_000)
        XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("output/archive.tar")), contents)
        let slugs = try await store.slugs(location: .cloud)
        XCTAssertTrue(slugs.isEmpty)
        try await store.assignUploadSlug(job: job, provisional: "abcd1234", slug: "4321abcd", location: .cloud)
        try await store.publish(job: job, slug: "4321abcd", location: .cloud)
        let recovered = try await store.recover(job: job)
        XCTAssertEqual(recovered, .published("4321abcd"))
        let published = try await store.slugs(location: .cloud)
        XCTAssertEqual(published, ["4321abcd"])
    }

    func testDiscardRemovesOnlyUnpublishedWorkspace() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        let job = UUID()
        let workspace = try await store.createWorkspace(job: job, slug: "abcd1234")
        let archive = workspace.appendingPathComponent("output/archive.tar")
        try Data("unfinished".utf8).write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        try await store.discardWorkspace(job: job)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.path))

        let publishedJob = UUID()
        let publishedWorkspace = try await store.createWorkspace(job: publishedJob, slug: "abcd1234")
        let published = publishedWorkspace.appendingPathComponent("output/archive.tar")
        try Data("published".utf8).write(to: published)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: published.path)
        try await store.publish(job: publishedJob, slug: "abcd1234")
        do {
            try await store.discardWorkspace(job: publishedJob)
            XCTFail("Removed a published workspace")
        } catch SupervisorBackupStorageError.uncertainPublication {}
        let handle = try await store.openLocal(slug: "abcd1234")
        XCTAssertEqual(try handle.readToEnd(), Data("published".utf8))
        try handle.close()
    }

    func testRejectsConflictingMetadataAcrossLocations() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try SupervisorBackupStorage(directory: directory)
        func inspection(_ output: URL, name: String, protected: Bool) throws
            -> SupervisorBackupMetadataInspector.Result {
            let document = Data("""
            {"slug":"4321abcd","name":"\(name)","date":"2026-01-01T00:00:00+00:00",
             "type":"partial","compressed":true,"protected":\(protected),"folders":["ssl"],
             "homeassistant":{"version":"2026.12.2","exclude_database":false}}
            """.utf8)
            return try SupervisorBackupMetadataInspector.Result(
                metadata: JSONDecoder().decode(SupervisorBackupMetadata.self, from: document),
                document: document, seal: SupervisorRestorePipeline.seal(output, maximumBytes: 1000)
            )
        }
        func stage() async throws -> (UUID, URL) {
            let job = UUID()
            let workspace = try await storage.createWorkspace(job: job, slug: "abcd1234",
                                                              location: .cloud)
            let output = workspace.appendingPathComponent("output")
            let archive = output.appendingPathComponent("archive.tar")
            try Data("fixture".utf8).write(to: archive)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
            return (job, output)
        }
        let localJob = UUID()
        let local = try await storage.createWorkspace(job: localJob, slug: "abcd1234")
        let localOutput = local.appendingPathComponent("output")
        let localArchive = localOutput.appendingPathComponent("archive.tar")
        try Data("fixture".utf8).write(to: localArchive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: localArchive.path)
        try await storage.publishInspected(job: localJob, provisional: "abcd1234", location: .local,
                                           inspection: inspection(localOutput, name: "original", protected: true),
                                           maxArchiveBytes: 1000)
        let (conflictJob, conflictOutput) = try await stage()
        do {
            try await storage.publishInspected(job: conflictJob, provisional: "abcd1234", location: .cloud,
                                               inspection: inspection(conflictOutput, name: "different",
                                                                      protected: false),
                                               maxArchiveBytes: 1000)
            XCTFail("Published conflicting metadata")
        } catch SupervisorBackupStorageError.invalidArchive {}
        try await storage.discardWorkspace(job: conflictJob)
        let (matchingJob, matchingOutput) = try await stage()
        try await storage.publishInspected(job: matchingJob, provisional: "abcd1234", location: .cloud,
                                           inspection: inspection(matchingOutput, name: "original", protected: false),
                                           maxArchiveBytes: 1000)
        let snapshot = try await storage.metadataSnapshot(slug: "4321abcd")
        XCTAssertEqual(snapshot.count, 2)
    }

    func testTemporaryCloudBackupsAreSeparateAndRecoverable() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        let job = UUID()
        let workspace = try await store.createWorkspace(job: job, slug: "abcd1234", location: .cloud)
        let archive = workspace.appendingPathComponent("output/archive.tar")
        try Data("cloud backup".utf8).write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        try await store.publish(job: job, slug: "abcd1234", location: .cloud)
        let recovered = try await store.recover(job: job)
        XCTAssertEqual(recovered, .published("abcd1234"))
        let local = try await store.slugs(location: .local)
        let cloud = try await store.slugs(location: .cloud)
        XCTAssertTrue(local.isEmpty)
        XCTAssertEqual(cloud, ["abcd1234"])
        let handle = try await store.open(slug: "abcd1234", location: .cloud)
        XCTAssertEqual(try handle.readToEnd(), Data("cloud backup".utf8))
        try await store.delete(slug: "abcd1234", location: .cloud)
        try handle.seek(toOffset: 0)
        XCTAssertEqual(try handle.readToEnd(), Data("cloud backup".utf8))
        try handle.close()
        let remaining = try await store.slugs(location: .cloud)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPublishesWithoutOverwritingAndKeepsManifestForRecovery() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        XCTAssertThrowsError(try SupervisorBackupStorage(directory: directory))
        let job = UUID()
        let workspace = try await store.createWorkspace(job: job, slug: "abcd1234")
        let staged = workspace.appendingPathComponent("output/archive.tar")
        try Data("first".utf8).write(to: staged)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        try await store.publish(job: job, slug: "abcd1234")
        let published = directory.appendingPathComponent("local/abcd1234-\(job.uuidString.lowercased()).tar")
        XCTAssertEqual(try Data(contentsOf: published), Data("first".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("manifest.plist").path))
        let recovered = try await store.recover(job: job)
        XCTAssertEqual(recovered, .published("abcd1234"))

        let next = UUID()
        let another = try await store.createWorkspace(job: next, slug: "abcd1234")
        let duplicate = another.appendingPathComponent("output/archive.tar")
        try Data("second".utf8).write(to: duplicate)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: duplicate.path)
        do {
            try await store.publish(job: next, slug: "abcd1234")
            XCTFail("Published backup was overwritten")
        } catch is POSIXError {}
        XCTAssertEqual(try Data(contentsOf: published), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: duplicate), Data("second".utf8))
        let unpublished = try await store.recover(job: next)
        XCTAssertEqual(unpublished, .unpublished)
    }

    func testRejectsInvalidNamesAndUnsafeArchivePaths() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        do {
            _ = try await store.createWorkspace(job: UUID(), slug: "../bad")
            XCTFail("Invalid slug was accepted")
        } catch SupervisorBackupStorageError.invalidName {}
        let job = UUID()
        let workspace = try await store.createWorkspace(job: job, slug: "abcd1234")
        let target = directory.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: target)
        let archive = workspace.appendingPathComponent("output/archive.tar")
        try FileManager.default.createSymbolicLink(at: archive, withDestinationURL: target)
        do {
            try await store.publish(job: job, slug: "abcd1234")
            XCTFail("Symbolic link was accepted")
        } catch is POSIXError {}
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
        do {
            try await store.publish(job: job, slug: "abcd1235")
            XCTFail("Mismatched manifest was accepted")
        } catch SupervisorBackupStorageError.invalidManifest {}
    }

    func testLocalArchivesCanBeListedOpenedAndDeleted() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        let job = UUID()
        let workspace = try await store.createWorkspace(job: job, slug: "abcd1234")
        let staged = workspace.appendingPathComponent("output/archive.tar")
        try Data("backup contents".utf8).write(to: staged)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        try await store.publish(job: job, slug: "abcd1234")

        let slugs = try await store.localSlugs()
        XCTAssertEqual(slugs, ["abcd1234"])
        let handle = try await store.openLocal(slug: "abcd1234")
        defer { try? handle.close() }
        try await store.deleteLocal(slug: "abcd1234")
        XCTAssertEqual(try handle.readToEnd(), Data("backup contents".utf8))
        let remaining = try await store.localSlugs()
        XCTAssertEqual(remaining, [])
        do {
            _ = try await store.openLocal(slug: "abcd1234")
            XCTFail("Deleted backup was found")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .ENOENT)
        }
    }

    func testLocalArchiveAccessRejectsSymlinksAndDuplicateSlugs() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SupervisorBackupStorage(directory: directory)
        let local = directory.appendingPathComponent("local")
        let sentinel = directory.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        let first = local.appendingPathComponent("abcd1234-\(UUID().uuidString.lowercased()).tar")
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: sentinel)
        do {
            try await store.deleteLocal(slug: "abcd1234")
            XCTFail("Symbolic link was deleted")
        } catch is POSIXError {}
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))

        let second = local.appendingPathComponent("abcd1234-\(UUID().uuidString.lowercased()).tar")
        try Data("duplicate".utf8).write(to: second)
        do {
            _ = try await store.localSlugs()
            XCTFail("Duplicate slug was accepted")
        } catch SupervisorBackupStorageError.invalidArchive {
        } catch is POSIXError {
            // Either unsafe entry may be encountered first.
        }
        do {
            _ = try await store.openLocal(slug: "abcd1234")
            XCTFail("Duplicate slug was opened")
        } catch SupervisorBackupStorageError.invalidArchive {}
    }

    func testDetachingAppsEndpointReleasesBackupStorageLock() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backupDirectory = directory.appendingPathComponent("backups", isDirectory: true)
        let appsDirectory = directory.appendingPathComponent("apps", isDirectory: true)
        try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: appsDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        let apps = try SupervisorAppsEndpoint(directory: appsDirectory)
        do {
            let store = try SupervisorBackupStorage(directory: backupDirectory)
            apps.setPreUpdateBackup { [weak apps] _, _ in
                _ = apps
                _ = await store.daysUntilStale()
            }
            XCTAssertThrowsError(try SupervisorBackupStorage(directory: backupDirectory))
            await apps.detach()
        }

        let reopened = try SupervisorBackupStorage(directory: backupDirectory)
        let days = await reopened.daysUntilStale()
        XCTAssertGreaterThan(days, 0)
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }
}
