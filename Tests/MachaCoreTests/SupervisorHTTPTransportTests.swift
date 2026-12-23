import Darwin
import Foundation
import XCTest

@testable import MachaCore

@MainActor
final class SupervisorHTTPTransportTests: XCTestCase {
    func testPrivateUnixSocketAcceptsRequestsAndRequiresPrivateDirectory() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await SupervisorHTTPTransport.startPrivateSocket(directory: directory) { _ in
                .error(503, "Unavailable")
            }
            XCTFail("A non-private directory must be rejected")
        } catch SupervisorHTTPTransportError.invalidSocketDirectory {}
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let server = try await SupervisorHTTPTransport.startPrivateSocket(directory: directory) { request in
            SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: request.body)
        }
        do {
            let socket = directory.appendingPathComponent("supervisor.sock")
            let permissions = try FileManager.default.attributesOfItem(atPath: socket.path)[.posixPermissions] as? Int
            XCTAssertEqual(permissions, 0o600)
            let response = try await Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                process.arguments = [
                    "--silent", "--show-error", "--unix-socket", socket.path,
                    "--data", "fixture", "http://localhost/test",
                ]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
                return data
            }.value
            XCTAssertEqual(response, Data("fixture".utf8))
            try await server.stop()
            XCTAssertFalse(FileManager.default.fileExists(atPath: socket.path))
        } catch {
            try await server.stop()
            throw error
        }
    }

    func testPrivateUnixSocketDoesNotReplaceExistingEntryOrFollowDirectorySymlink() async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("supervisor.sock")
        try Data("keep".utf8).write(to: socket)
        do {
            _ = try await SupervisorHTTPTransport.startPrivateSocket(directory: directory) { _ in
                .error(503, "Unavailable")
            }
            XCTFail("An existing socket path must be rejected")
        } catch SupervisorHTTPTransportError.invalidSocketDirectory {}
        XCTAssertEqual(try Data(contentsOf: socket), Data("keep".utf8))

        let link = URL(fileURLWithPath: "/tmp/macha-link-\(UUID().uuidString.lowercased())")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        defer { try? FileManager.default.removeItem(at: link) }
        do {
            _ = try await SupervisorHTTPTransport.startPrivateSocket(directory: link) { _ in
                .error(503, "Unavailable")
            }
            XCTFail("A symlinked socket directory must be rejected")
        } catch SupervisorHTTPTransportError.invalidSocketDirectory {}

        let nested = directory.appendingPathComponent("nested")
        try FileManager.default.createDirectory(
            at: nested, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        do {
            _ = try await SupervisorHTTPTransport.startPrivateSocket(directory: nested) { _ in
                .error(503, "Unavailable")
            }
            XCTFail("Socket directory must be directly under the protected temporary directory")
        } catch SupervisorHTTPTransportError.invalidSocketDirectory {}
    }

    func testAuthenticatedRequestsAndBodyLimits() async throws {
        let token = String(repeating: "a", count: 48)
        let server = try await SupervisorHTTPTransport.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token
        ) { request in
            SupervisorHTTPResponse(status: 200, contentType: "text/plain", body: request.body)
        }
        do {
            let serverPort = await server.port
            let port = try XCTUnwrap(serverPort)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/test"))
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data("fixture".utf8)

            let (_, unauthenticated) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((unauthenticated as? HTTPURLResponse)?.statusCode, 401)

            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (response, authenticated) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((authenticated as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(response, Data("fixture".utf8))

            var supervisorTokenRequest = URLRequest(url: url)
            supervisorTokenRequest.httpMethod = "POST"
            supervisorTokenRequest.httpBody = Data("fixture".utf8)
            supervisorTokenRequest.setValue(token, forHTTPHeaderField: "X-Supervisor-Token")
            let (svData, svResp) = try await URLSession.shared.data(for: supervisorTokenRequest)
            XCTAssertEqual((svResp as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(svData, Data("fixture".utf8))

            supervisorTokenRequest.setValue("invalid", forHTTPHeaderField: "X-Supervisor-Token")
            supervisorTokenRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (_, svInvalidPrecedence) = try await URLSession.shared.data(for: supervisorTokenRequest)
            XCTAssertEqual((svInvalidPrecedence as? HTTPURLResponse)?.statusCode, 401)

            var hassioKeyRequest = URLRequest(url: url)
            hassioKeyRequest.httpMethod = "POST"
            hassioKeyRequest.httpBody = Data("fixture".utf8)
            hassioKeyRequest.setValue(token, forHTTPHeaderField: "X-Hassio-Key")
            let (hkData, hkResp) = try await URLSession.shared.data(for: hassioKeyRequest)
            XCTAssertEqual((hkResp as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(hkData, Data("fixture".utf8))

            hassioKeyRequest.setValue("wrong", forHTTPHeaderField: "X-Hassio-Key")
            let (_, hkInvalid) = try await URLSession.shared.data(for: hassioKeyRequest)
            XCTAssertEqual((hkInvalid as? HTTPURLResponse)?.statusCode, 401)

            request.httpBody = Data(repeating: 1, count: 65537)
            let (_, oversized) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((oversized as? HTTPURLResponse)?.statusCode, 413)
            try await server.stop()
        } catch {
            try await server.stop()
            throw error
        }
    }

    func testRejectsOtherPeersAndWildcardBinding() async throws {
        let token = String(repeating: "b", count: 48)
        do {
            _ = try await SupervisorHTTPTransport.start(
                host: "0.0.0.0", port: 0, guest: "127.0.0.1", token: token
            ) { _ in .error(503, "Unavailable") }
            XCTFail("Wildcard listener should be rejected")
        } catch SupervisorHTTPTransportError.invalidAddress {
        }

        let server = try await SupervisorHTTPTransport.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.2", token: token
        ) { _ in .error(503, "Unavailable") }
        do {
            let serverPort = await server.port
            let port = try XCTUnwrap(serverPort)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))
            do {
                _ = try await URLSession.shared.data(from: url)
                XCTFail("An unexpected peer should be disconnected")
            } catch is URLError {
            }
            try await server.stop()
        } catch {
            try await server.stop()
            throw error
        }
    }

    func testStreamsResponseWithBackpressure() async throws {
        let token = String(repeating: "c", count: 48)
        let payload = Data(repeating: 42, count: 100_000)
        let server = try await SupervisorHTTPTransport.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token
        ) { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(payload)
                continuation.finish()
            }
            return SupervisorHTTPResponse(status: 200, contentType: "text/plain", stream: stream)
        }
        do {
            let serverPort = await server.port
            let port = try XCTUnwrap(serverPort)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/"))
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (response, metadata) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((metadata as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(response, payload)
            try await server.stop()
        } catch {
            try await server.stop()
            throw error
        }
    }

    func testStreamsMultipartUploadToPrivateStagingAndRejectsOversize() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let token = String(repeating: "f", count: 48)
        let server = try await SupervisorHTTPTransport.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            uploads: .init(directory: directory, maximumArchiveBytes: 4_100_000)
        ) { request in
            do {
                guard let upload = request.upload else { return .error(400, "Missing upload") }
                let reader = try upload.openForReading()
                let data = try reader.readToEnd() ?? Data()
                try reader.close()
                return SupervisorHTTPResponse(status: 200, contentType: "application/octet-stream", body: data)
            } catch {
                return .error(500, "Unable to read upload")
            }
        }
        do {
            let serverPort = await server.port
            let port = try XCTUnwrap(serverPort)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/backups/new/upload?location=.local"))
            let prefix = Data(
                "--test-boundary\r\nContent-Disposition: form-data; name=\"section-0\"\r\nContent-Type: application/octet-stream\r\n\r\n"
                    .utf8)
            let suffix = Data("\r\n--test-boundary--\r\n".utf8)
            let payload = Data(repeating: 42, count: 4_000_000)
            func sendRawUpload(authorization: String?, body: Data) async throws -> String {
                try await Task.detached {
                    let fd = socket(AF_INET, SOCK_STREAM, 0)
                    guard fd >= 0 else { throw POSIXError(.EIO) }
                    defer { close(fd) }
                    var noSigPipe: Int32 = 1
                    _ = setsockopt(
                        fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                        socklen_t(MemoryLayout<Int32>.size))
                    var timeout = timeval(tv_sec: 5, tv_usec: 0)
                    guard
                        setsockopt(
                            fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                            socklen_t(MemoryLayout<timeval>.size)) == 0
                    else { throw POSIXError(.EIO) }
                    var address = sockaddr_in()
                    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    address.sin_family = sa_family_t(AF_INET)
                    address.sin_port = in_port_t(port).bigEndian
                    address.sin_addr = in_addr(s_addr: in_addr_t(0x7f00_0001).bigEndian)
                    guard
                        withUnsafePointer(
                            to: &address,
                            {
                                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                                }
                            }) == 0
                    else { throw POSIXError(.EIO) }
                    var head =
                        "POST /backups/new/upload?location=.local HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
                    if let authorization { head += "Authorization: \(authorization)\r\n" }
                    head +=
                        "Content-Type: multipart/form-data; boundary=test-boundary\r\nContent-Length: \(body.count)\r\n\r\n"
                    let wire = Data(head.utf8) + body
                    wire.withUnsafeBytes { bytes in
                        var offset = 0
                        while offset < bytes.count {
                            let count = Darwin.write(
                                fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                            if count <= 0 { break }
                            offset += count
                        }
                    }
                    var result = Data()
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let count = Darwin.read(fd, &buffer, buffer.count)
                        if count <= 0 { break }
                        result.append(contentsOf: buffer.prefix(count))
                        if result.range(of: Data("\r\n".utf8)) != nil { break }
                    }
                    let lineEnd = result.range(of: Data("\r\n".utf8))?.lowerBound ?? result.endIndex
                    return String(decoding: result[..<lineEnd], as: UTF8.self)
                }.value
            }

            let unauthorizedStatus = try await sendRawUpload(authorization: nil, body: prefix + payload + suffix)
            XCTAssertTrue(unauthorizedStatus.hasPrefix("HTTP/1.1 401"), unauthorizedStatus)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=test-boundary", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = prefix + payload + suffix
            let (received, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(received, payload)

            let multipart = prefix + payload + suffix
            let chunkedResponse = try await Task.detached {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else { throw POSIXError(.EIO) }
                defer { close(fd) }
                var timeout = timeval(tv_sec: 5, tv_usec: 0)
                guard
                    setsockopt(
                        fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                        socklen_t(MemoryLayout<timeval>.size)) == 0
                else { throw POSIXError(.EIO) }
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = in_port_t(port).bigEndian
                address.sin_addr = in_addr(s_addr: in_addr_t(0x7f00_0001).bigEndian)
                guard
                    withUnsafePointer(
                        to: &address,
                        {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }) == 0
                else { throw POSIXError(.EIO) }
                func send(_ data: Data) throws {
                    try data.withUnsafeBytes { bytes in
                        var offset = 0
                        while offset < bytes.count {
                            let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                            guard count > 0 else { throw POSIXError(.EIO) }
                            offset += count
                        }
                    }
                }
                try send(
                    Data(
                        "POST /backups/new/upload HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\nContent-Type: multipart/form-data; boundary=\"test-boundary\"\r\nTransfer-Encoding: chunked\r\n\r\n"
                            .utf8))
                for start in stride(from: 0, to: multipart.count, by: 4093) {
                    let chunk = multipart[start..<min(start + 4093, multipart.count)]
                    try send(Data("\(String(chunk.count, radix: 16))\r\n".utf8))
                    try send(Data(chunk))
                    try send(Data("\r\n".utf8))
                }
                try send(Data("0\r\n\r\n".utf8))
                var result = Data()
                var buffer = [UInt8](repeating: 0, count: 8192)
                while true {
                    let count = Darwin.read(fd, &buffer, buffer.count)
                    guard count >= 0 else { throw POSIXError(.EIO) }
                    if count == 0 { return result }
                    result.append(contentsOf: buffer.prefix(count))
                }
            }.value
            let headerEnd = try XCTUnwrap(chunkedResponse.range(of: Data("\r\n\r\n".utf8)))
            XCTAssertTrue(
                String(decoding: chunkedResponse[..<headerEnd.lowerBound], as: UTF8.self)
                    .hasPrefix("HTTP/1.1 200"))
            XCTAssertEqual(Data(chunkedResponse[headerEnd.upperBound...]), payload)

            let oversizedStatus = try await sendRawUpload(
                authorization: "Bearer \(token)",
                body: prefix + Data(repeating: 1, count: 4_100_001) + suffix)
            XCTAssertTrue(oversizedStatus.hasPrefix("HTTP/1.1 413"), oversizedStatus)

            request.httpBody = prefix + Data("incomplete".utf8)
            let (_, malformed) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((malformed as? HTTPURLResponse)?.statusCode, 400)
            try await server.stop()
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        } catch {
            try await server.stop()
            throw error
        }
    }

    func testInterruptedUploadRemovesStagingWithoutInvokingHandler() async throws {
        actor Calls {
            var count = 0
            func record() { count += 1 }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = Calls()
        let token = String(repeating: "g", count: 48)
        let server = try await SupervisorHTTPTransport.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token,
            uploads: .init(directory: directory, maximumArchiveBytes: 200_000)
        ) { _ in
            await calls.record()
            return .error(500, "Unexpected handler invocation")
        }
        do {
            let serverPort = await server.port
            let port = try XCTUnwrap(serverPort)
            try await Task.detached {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else { throw POSIXError(.EIO) }
                defer { close(fd) }
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = in_port_t(port).bigEndian
                address.sin_addr = in_addr(s_addr: in_addr_t(0x7f00_0001).bigEndian)
                guard
                    withUnsafePointer(
                        to: &address,
                        {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }) == 0
                else { throw POSIXError(.EIO) }
                let message =
                    "POST /backups/new/upload HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\nContent-Type: multipart/form-data; boundary=unfinished\r\nTransfer-Encoding: chunked\r\n\r\n"
                guard message.withCString({ Darwin.write(fd, $0, message.utf8.count) }) == message.utf8.count
                else { throw POSIXError(.EIO) }
                for _ in 0..<200 {
                    if try !FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty { return }
                    try await Task.sleep(for: .milliseconds(10))
                }
                throw POSIXError(.ETIMEDOUT)
            }.value
            var cleaned = false
            for _ in 0..<200 {
                if try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty {
                    cleaned = true
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(cleaned)
            let count = await calls.count
            XCTAssertEqual(count, 0)
            try await server.stop()
        } catch {
            try await server.stop()
            throw error
        }
    }

    func testSupervisorLogEndpointServesSnapshotAndFollow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = try SupervisorLog(directory: directory)
        try log.record("first event")
        try log.record("second event")
        let endpoint = SupervisorLogEndpoint(log: log)
        let token = String(repeating: "d", count: 48)
        let server = try await SupervisorHTTPTransport.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token
        ) { endpoint.response(to: $0) }
        do {
            let serverPort = await server.port
            let port = try XCTUnwrap(serverPort)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/supervisor/logs"))
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("entries=:-1:", forHTTPHeaderField: "Range")
            let (response, metadata) = try await URLSession.shared.data(for: request)
            let headers = try XCTUnwrap(metadata as? HTTPURLResponse)
            XCTAssertEqual(headers.statusCode, 200)
            XCTAssertNotNil(headers.value(forHTTPHeaderField: "X-First-Cursor"))
            XCTAssertTrue(String(decoding: response, as: UTF8.self).contains("second event"))
            XCTAssertFalse(String(decoding: response, as: UTF8.self).contains("first event"))

            let streamed = try await Task.detached {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else { throw POSIXError(.EIO) }
                defer { close(fd) }
                var timeout = timeval(tv_sec: 5, tv_usec: 0)
                guard
                    setsockopt(
                        fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                        socklen_t(MemoryLayout<timeval>.size)) == 0
                else { throw POSIXError(.EIO) }
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = in_port_t(port).bigEndian
                address.sin_addr = in_addr(s_addr: in_addr_t(0x7f00_0001).bigEndian)
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard connected == 0 else { throw POSIXError(.EIO) }
                let message =
                    "GET /supervisor/logs/follow?lines=2 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\n\r\n"
                let sent = message.withCString { Darwin.write(fd, $0, message.utf8.count) }
                guard sent == message.utf8.count else { throw POSIXError(.EIO) }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                var added = false
                while true {
                    let count = Darwin.read(fd, &buffer, buffer.count)
                    guard count > 0 else { throw POSIXError(.EIO) }
                    data.append(contentsOf: buffer.prefix(count))
                    let text = String(decoding: data, as: UTF8.self)
                    if text.contains("second event"), !added {
                        try log.record("live event")
                        added = true
                    }
                    if text.contains("live event") { return text }
                }
            }.value
            XCTAssertTrue(streamed.contains("first event"))
            XCTAssertTrue(streamed.contains("live event"))
            try await server.stop()
        } catch {
            try await server.stop()
            throw error
        }
    }

    func testRouterServesJobsAndLogsWithoutEnablingOtherOperations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = try SupervisorLog(directory: directory.appendingPathComponent("logs"))
        try log.record("supervisor event")
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let job = try await jobs.start(.backup)
        let backupsDirectory = directory.appendingPathComponent("backups")
        try FileManager.default.createDirectory(
            at: backupsDirectory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let backups = try SupervisorBackupStorage(directory: backupsDirectory)
        let backupJob = UUID()
        let workspace = try await backups.createWorkspace(job: backupJob, slug: "abcd1234")
        let archive = workspace.appendingPathComponent("output/archive.tar")
        let contents = Data(repeating: 42, count: 160_000)
        try contents.write(to: archive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        try await backups.publish(job: backupJob, slug: "abcd1234")
        let cloudJob = UUID()
        let cloudWorkspace = try await backups.createWorkspace(job: cloudJob, slug: "abcd5678", location: .cloud)
        let cloudArchive = cloudWorkspace.appendingPathComponent("output/archive.tar")
        try contents.write(to: cloudArchive)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cloudArchive.path)
        try await backups.publish(job: cloudJob, slug: "abcd5678", location: .cloud)
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: log),
            jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: backups))
        let token = String(repeating: "e", count: 48)
        let server = try await SupervisorHTTPTransport.start(
            host: "127.0.0.1", port: 0, guest: "127.0.0.1", token: token
        ) { await router.response(to: $0) }
        do {
            let serverPort = await server.port
            let port = try XCTUnwrap(serverPort)
            let id = job.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            for (path, status) in [
                ("/supervisor/logs", 200), ("/jobs/\(id)", 200), ("/backups", 503),
                ("/unknown/endpoint", 404),
                ("/backups/abcd1234/download?location=.local", 200),
                ("/backups/abcd1234/download?location=.cloud_backup", 404),
                ("/backups/abcd5678/download", 200),
                ("/backups/abcd5678/download?location=.cloud_backup", 200),
                ("/backups/00000000/download", 404),
            ] {
                var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                let (data, response) = try await URLSession.shared.data(for: request)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, status)
                if path == "/supervisor/logs" {
                    XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("supervisor event"))
                }
                if path == "/backups/abcd1234/download?location=.local" || path.hasPrefix("/backups/abcd5678/download")
                {
                    let httpResponse = try XCTUnwrap(response as? HTTPURLResponse)
                    let expectedSlug = path.contains("abcd1234") ? "abcd1234" : "abcd5678"
                    XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "Content-Type"), "application/x-tar")
                    XCTAssertEqual(
                        httpResponse.value(forHTTPHeaderField: "Content-Disposition"),
                        "attachment; filename=\"\(expectedSlug).tar\"")
                    XCTAssertEqual(data, contents)
                }
            }
            try await server.stop()
        } catch {
            try await server.stop()
            throw error
        }
    }

    func testRouterAliasesHomeAssistantPathsAndReturnsNotFoundForUnknownRoutes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = try SupervisorLog(directory: directory.appendingPathComponent("logs"))
        let jobsDirectory = directory.appendingPathComponent("jobs")
        try FileManager.default.createDirectory(
            at: jobsDirectory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let jobs = try SupervisorJobs(directory: jobsDirectory)
        let backupsDirectory = directory.appendingPathComponent("backups")
        try FileManager.default.createDirectory(
            at: backupsDirectory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let backups = try SupervisorBackupStorage(directory: backupsDirectory)
        let status = SupervisorStatusEndpoint(timezone: "UTC") {
            SupervisorStatusEndpoint.Facts(
                supervisorVersion: "0.1.0", coreVersion: "2026.12.2", image: "example/core",
                guestAddress: "192.0.2.2", gateway: "192.0.2.1", subnet: "192.0.2.0/24",
                hostname: "test-host", operatingSystem: "macOS", architecture: "aarch64",
                port: 8123, ssl: false, diskFree: 1, diskTotal: 3, diskUsed: 2,
                healthy: true, internetAvailable: false
            )
        }
        let router = SupervisorRouter(
            logs: SupervisorLogEndpoint(log: log),
            jobs: SupervisorJobEndpoint(jobs: jobs),
            downloads: SupervisorBackupDownloadEndpoint(storage: backups),
            status: status,
            coreCheck: SupervisorCoreCheckEndpoint(
                check: { _ in
                    SupervisorHTTPResponse(
                        status: 200, contentType: "application/json",
                        body: Data(#"{"result":"valid","errors":null}"#.utf8))
                }, report: { _ in }),
            coreRestart: SupervisorCoreRestartEndpoint(restart: { _ in }, report: { _ in })
        )

        let unknown = await router.response(
            to: .init(method: "GET", target: "/does/not/exist", range: nil, body: Data()))
        XCTAssertEqual(unknown.status, 404)

        let wrongMethod = await router.response(
            to: .init(method: "GET", target: "/homeassistant/restart", range: nil, body: Data()))
        XCTAssertEqual(wrongMethod.status, 405)

        let info = await router.response(
            to: .init(method: "GET", target: "/homeassistant/info", range: nil, body: Data()))
        XCTAssertEqual(info.status, 200)

        let options = await router.response(
            to: .init(
                method: "POST", target: "/homeassistant/options", range: nil,
                body: Data(#"{"port":8443}"#.utf8)))
        XCTAssertEqual(options.status, 200)

        let check = await router.response(
            to: .init(method: "POST", target: "/homeassistant/check", range: nil, body: Data()))
        XCTAssertEqual(check.status, 200)

        let restart = await router.response(
            to: .init(
                method: "POST", target: "/homeassistant/restart", range: nil,
                body: Data(#"{"safe_mode":true,"force":true}"#.utf8)))
        XCTAssertEqual(restart.status, 200)
    }
}
