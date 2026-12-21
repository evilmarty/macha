import Foundation
import XCTest

@testable import MachaCore

final class SupervisorLogEndpointTests: XCTestCase {
    private static let testBootID = "0123456789abcdef0123456789abcdef"

    private func makeLogDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return dir
    }

    private func bodyString(_ response: SupervisorHTTPResponse) throws -> String {
        guard case .data(let data) = response.body else {
            XCTFail("Expected static data body")
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    func testAcceptHeaderNegotiation() async throws {
        let dir = try makeLogDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = try SupervisorLog(directory: dir)
        try log.write(Data("line 1\n".utf8))
        let endpoint = SupervisorLogEndpoint(log: log, bootID: { Self.testBootID })

        // Default (nil) -> text/plain
        let defaultRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs", range: nil, body: Data()))
        XCTAssertEqual(defaultRes.status, 200)
        XCTAssertEqual(defaultRes.contentType, "text/plain")

        // Explicit text/x-log -> text/x-log
        let xLogRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs", range: nil, body: Data(), accept: "text/x-log"))
        XCTAssertEqual(xLogRes.status, 200)
        XCTAssertEqual(xLogRes.contentType, "text/x-log")

        // Explicit text/plain -> text/plain
        let plainRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs", range: nil, body: Data(), accept: "text/plain"))
        XCTAssertEqual(plainRes.status, 200)
        XCTAssertEqual(plainRes.contentType, "text/plain")

        // Quality preference selects text/x-log over text/plain
        let weightedRes = endpoint.response(
            to: .init(
                method: "GET", target: "/supervisor/logs", range: nil, body: Data(),
                accept: "text/plain;q=0.5, text/x-log;q=0.9"))
        XCTAssertEqual(weightedRes.status, 200)
        XCTAssertEqual(weightedRes.contentType, "text/x-log")

        // Wildcard falls back to text/plain
        let wildcardRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs", range: nil, body: Data(), accept: "*/*"))
        XCTAssertEqual(wildcardRes.status, 200)
        XCTAssertEqual(wildcardRes.contentType, "text/plain")

        // Unacceptable media type -> 406
        let notAcceptable = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs", range: nil, body: Data(), accept: "application/json"))
        XCTAssertEqual(notAcceptable.status, 406)

        // q=0 excludes type -> 406 when nothing else matches
        let zeroQuality = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs", range: nil, body: Data(), accept: "text/plain;q=0"))
        XCTAssertEqual(zeroQuality.status, 406)
    }

    func testNoColorsStripsANSIOnSnapshotAndValidatesQuery() async throws {
        let dir = try makeLogDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = try SupervisorLog(directory: dir)
        let colored = "\u{1B}[32mINFO\u{1B}[0m hello \u{1B}[1;31mworld\u{1B}[0m\n"
        try log.write(Data(colored.utf8))
        let endpoint = SupervisorLogEndpoint(log: log, bootID: { Self.testBootID })

        // Without no_colors, ANSI codes remain
        let rawRes = endpoint.response(to: .init(method: "GET", target: "/supervisor/logs", range: nil, body: Data()))
        XCTAssertEqual(rawRes.status, 200)
        XCTAssertEqual(try bodyString(rawRes), colored)

        // Bare ?no_colors strips ANSI codes
        let bareRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs?no_colors", range: nil, body: Data()))
        XCTAssertEqual(bareRes.status, 200)
        XCTAssertEqual(try bodyString(bareRes), "INFO hello world\n")

        // ?no_colors=true and ?no_colors=1 strip ANSI codes
        let trueRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs?no_colors=true", range: nil, body: Data()))
        XCTAssertEqual(trueRes.status, 200)
        XCTAssertEqual(try bodyString(trueRes), "INFO hello world\n")

        let oneRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs?no_colors=1", range: nil, body: Data()))
        XCTAssertEqual(oneRes.status, 200)
        XCTAssertEqual(try bodyString(oneRes), "INFO hello world\n")

        // ?no_colors=0 and ?no_colors=false keep ANSI codes
        let falseRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs?no_colors=false", range: nil, body: Data()))
        XCTAssertEqual(falseRes.status, 200)
        XCTAssertEqual(try bodyString(falseRes), colored)

        let zeroRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs?no_colors=0", range: nil, body: Data()))
        XCTAssertEqual(zeroRes.status, 200)
        XCTAssertEqual(try bodyString(zeroRes), colored)

        // Invalid value or duplicate query parameter -> 400
        let invalidRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs?no_colors=maybe", range: nil, body: Data()))
        XCTAssertEqual(invalidRes.status, 400)

        let duplicateRes = endpoint.response(
            to: .init(method: "GET", target: "/supervisor/logs?no_colors=1&no_colors=0", range: nil, body: Data()))
        XCTAssertEqual(duplicateRes.status, 400)
    }

    func testNoColorsStripsSplitANSISequencesInFollowStream() async throws {
        let dir = try makeLogDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let log = try SupervisorLog(directory: dir)
        try log.write(Data("\u{1B}[33mstart\u{1B}[0m\n".utf8))
        let endpoint = SupervisorLogEndpoint(log: log, bootID: { Self.testBootID })

        let res = endpoint.response(
            to: .init(
                method: "GET",
                target: "/supervisor/logs/follow?no_colors=1",
                range: nil,
                body: Data(),
                accept: "text/x-log"
            ))
        XCTAssertEqual(res.status, 200)
        XCTAssertEqual(res.contentType, "text/x-log")
        guard case .stream(let stream) = res.body else {
            return XCTFail("Expected streaming response")
        }

        var iterator = stream.makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(String(decoding: first ?? Data(), as: UTF8.self), "start\n")

        // Write an ANSI sequence split across two chunks
        try log.write(Data("mid \u{1B}[3".utf8))
        try log.write(Data("1mred\u{1B}[0m\n".utf8))

        var collected = ""
        while !collected.contains("\n") {
            guard let chunk = try await iterator.next() else { break }
            collected += String(decoding: chunk, as: UTF8.self)
        }
        XCTAssertEqual(collected, "mid red\n")
    }

    func testSupervisorBootsLogRoutesThroughRouter() async throws {
        let dir = try makeLogDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logDir = dir.appendingPathComponent("logs", isDirectory: true)
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let backupsDir = dir.appendingPathComponent("backups", isDirectory: true)
        for sub in [logDir, jobsDir, backupsDir] {
            try FileManager.default.createDirectory(
                at: sub, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }

        let log = try SupervisorLog(directory: logDir)
        try log.write(Data("\u{1B}[36mboot-log\u{1B}[0m\n".utf8))
        let logEndpoint = SupervisorLogEndpoint(log: log, bootID: { Self.testBootID })
        let router = SupervisorRouter(
            logs: logEndpoint,
            jobs: SupervisorJobEndpoint(jobs: try SupervisorJobs(directory: jobsDir)),
            downloads: SupervisorBackupDownloadEndpoint(storage: try SupervisorBackupStorage(directory: backupsDir))
        )

        // /supervisor/logs/boots/0
        let boot0 = await router.response(
            to: .init(
                method: "GET", target: "/supervisor/logs/boots/0?no_colors=1", range: nil, body: Data(),
                accept: "text/x-log"
            ))
        XCTAssertEqual(boot0.status, 200)
        XCTAssertEqual(boot0.contentType, "text/x-log")
        XCTAssertEqual(try bodyString(boot0), "boot-log\n")

        // /supervisor/logs/boots/{bootid}/latest
        let bootIDLatest = await router.response(
            to: .init(
                method: "GET", target: "/supervisor/logs/boots/\(Self.testBootID)/latest", range: nil, body: Data()
            ))
        XCTAssertEqual(bootIDLatest.status, 200)
        XCTAssertEqual(bootIDLatest.contentType, "text/plain")
        XCTAssertEqual(try bodyString(bootIDLatest), "\u{1B}[36mboot-log\u{1B}[0m\n")

        // /supervisor/logs/boots/{bootid}/follow
        let bootFollow = await router.response(
            to: .init(
                method: "GET", target: "/supervisor/logs/boots/0/follow", range: nil, body: Data()
            ))
        XCTAssertEqual(bootFollow.status, 200)
        if case .stream = bootFollow.body {} else { XCTFail("Expected stream") }

        // /v2/supervisor/logs/boots/0/latest
        let v2Boot = await router.response(
            to: .init(
                method: "GET", target: "/v2/supervisor/logs/boots/0/latest?no_colors", range: nil, body: Data(),
                accept: "text/x-log"
            ))
        XCTAssertEqual(v2Boot.status, 200)
        XCTAssertEqual(v2Boot.contentType, "text/x-log")
        XCTAssertEqual(try bodyString(v2Boot), "boot-log\n")

        // Unknown boot ID -> 400
        let invalidBoot = await router.response(
            to: .init(
                method: "GET", target: "/supervisor/logs/boots/invalidboot", range: nil, body: Data()
            ))
        XCTAssertEqual(invalidBoot.status, 400)

        // Unknown subpath under boots -> 404
        let invalidSubpath = await router.response(
            to: .init(
                method: "GET", target: "/supervisor/logs/boots/0/unknown", range: nil, body: Data()
            ))
        XCTAssertEqual(invalidSubpath.status, 404)
    }
}
