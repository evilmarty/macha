import Darwin
import Foundation
import XCTest
@testable import MachaCore

final class SupervisorConfigurationLayoutTests: XCTestCase {
    func testMigrationSeparatesConfigurationAndSSLWithoutChangingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config")
        let ssl = config.appendingPathComponent(".macha-ssl")
        try FileManager.default.createDirectory(at: ssl, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data("config".utf8).write(to: config.appendingPathComponent("configuration.yaml"))
        try Data("certificate".utf8).write(to: ssl.appendingPathComponent("certificate.pem"))

        try SupervisorConfigurationLayout.migrate(directory: root)
        let data = root.appendingPathComponent("config/homeassistant")
        XCTAssertEqual(try Data(contentsOf: data.appendingPathComponent("configuration.yaml")), Data("config".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: data.appendingPathComponent(".macha-ssl").path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("config/.macha-ssl/certificate.pem")),
                       Data("certificate".utf8))
        try SupervisorConfigurationLayout.migrate(directory: root)
    }

    func testMigrationResumesAfterEachFilesystemTransition() throws {
        for transition in 0...5 {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let config = root.appendingPathComponent("config")
            let ssl = config.appendingPathComponent(".macha-ssl")
            try FileManager.default.createDirectory(at: ssl, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data("config".utf8).write(to: config.appendingPathComponent("configuration.yaml"))
            try Data("certificate".utf8).write(to: ssl.appendingPathComponent("certificate.pem"))
            var configInfo = stat()
            var sslInfo = stat()
            XCTAssertEqual(lstat(config.path, &configInfo), 0)
            XCTAssertEqual(lstat(ssl.path, &sslInfo), 0)
            let id = UUID()
            let stage = root.appendingPathComponent(".macha-config-\(id.uuidString.lowercased())")
            let document: [String: Any] = [
                "version": 1, "stage": id.uuidString,
                "config": ["device": configInfo.st_dev, "inode": configInfo.st_ino],
                "ssl": ["device": sslInfo.st_dev, "inode": sslInfo.st_ino]
            ]
            let journal = root.appendingPathComponent(".macha-config-migration")
            try JSONSerialization.data(withJSONObject: document).write(to: journal)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
            if transition >= 1 {
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            if transition >= 2 {
                try FileManager.default.moveItem(at: config, to: stage.appendingPathComponent("homeassistant"))
            }
            if transition >= 3 {
                try FileManager.default.moveItem(at: stage.appendingPathComponent("homeassistant/.macha-ssl"),
                                                 to: stage.appendingPathComponent(".macha-ssl"))
            }
            if transition >= 4 {
                try FileManager.default.moveItem(at: stage, to: config)
            }
            if transition >= 5 {
                let marker = root.appendingPathComponent(".macha-config-layout")
                try Data(#"{"version":1}"#.utf8).write(to: marker)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
            }
            try SupervisorConfigurationLayout.migrate(directory: root)
            XCTAssertEqual(try Data(contentsOf: config.appendingPathComponent("homeassistant/configuration.yaml")),
                           Data("config".utf8), "transition \(transition)")
            XCTAssertEqual(try Data(contentsOf: config.appendingPathComponent(".macha-ssl/certificate.pem")),
                           Data("certificate".utf8), "transition \(transition)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path), "transition \(transition)")
        }
    }

    func testRestoreSwapsConfigurationAndSSLAsOneUnit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapper = root.appendingPathComponent("config")
        try FileManager.default.createDirectory(at: wrapper.appendingPathComponent(".macha-ssl"),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data("old".utf8).write(to: wrapper.appendingPathComponent("configuration.yaml"))
        try Data("old ssl".utf8).write(to: wrapper.appendingPathComponent(".macha-ssl/cert"))
        try SupervisorConfigurationLayout.migrate(directory: root)
        let id = UUID()
        let journal = SupervisorRestoreJournal(directory: root)
        try journal.begin(job: id)
        let candidate = try SupervisorRestoreCandidate.prepare(directory: root, job: id, preserveDatabase: false)
        try Data("new".utf8).write(to: candidate.appendingPathComponent("homeassistant/configuration.yaml"))
        try Data("new ssl".utf8).write(to: candidate.appendingPathComponent(".macha-ssl/cert"))
        let instruction = candidate.appendingPathComponent("homeassistant/.HA_RESTORE")
        try Data("secret".utf8).write(to: instruction)
        XCTAssertThrowsError(try journal.prepare(job: id))
        try FileManager.default.removeItem(at: instruction)
        try journal.prepare(job: id)
        try journal.commit(job: id)
        XCTAssertEqual(try Data(contentsOf: wrapper.appendingPathComponent("homeassistant/configuration.yaml")),
                       Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: wrapper.appendingPathComponent(".macha-ssl/cert")),
                       Data("new ssl".utf8))
        XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent(".macha-ssl/cert")),
                       Data("old ssl".utf8))
    }
}
