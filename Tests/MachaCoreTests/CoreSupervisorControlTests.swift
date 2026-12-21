import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import XCTest

@testable import MachaCore

private final class ControlFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [[String: Any]] = []
    private var selection: [String]
    private var earlyDisconnects: Int
    let version: String
    let reject: String?
    let wrongID: Bool
    let respond: Bool
    let greetingType: String
    let fragmentResponses: Bool

    init(
        selection: [String] = [], version: String = CoreVersion.minimumSupportedString,
        reject: String? = nil, wrongID: Bool = false, respond: Bool = true,
        earlyDisconnects: Int = 0, greetingType: String = "auth_ok",
        fragmentResponses: Bool = false
    ) {
        self.selection = selection
        self.version = version
        self.reject = reject
        self.wrongID = wrongID
        self.respond = respond
        self.earlyDisconnects = earlyDisconnects
        self.greetingType = greetingType
        self.fragmentResponses = fragmentResponses
    }

    func disconnectOnConnect() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard earlyDisconnects > 0 else { return false }
        earlyDisconnects -= 1
        return true
    }

    func commands() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func response(to request: [String: Any]) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        received.append(request)
        guard respond, let type = request["type"] as? String, let id = request["id"] as? Int else { return nil }
        var result: Any = NSNull()
        switch type {
        case "get_config":
            result = ["state": "RUNNING"]
        case "backup/agents/info":
            result = ["agents": [["agent_id": "hassio.local"]]]
        case "backup/config/info":
            result = ["config": ["create_backup": ["agent_ids": selection]]]
        case "backup/config/update":
            if let create = request["create_backup"] as? [String: Any],
                let ids = create["agent_ids"] as? [String]
            {
                selection = ids
            }
        case "config/auth/list":
            result = [
                [
                    "id": "user-1", "name": "Example", "username": "example",
                    "group_ids": ["system-admin"], "is_active": true,
                ]
            ]
        default:
            break
        }
        return ["id": wrongID ? id + 1 : id, "type": "result", "success": type != reject, "result": result]
    }
}

private final class ControlFixtureFrames: ChannelInboundHandler, Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    private let fixture: ControlFixture

    init(_ fixture: ControlFixture) { self.fixture = fixture }

    func handlerAdded(context: ChannelHandlerContext) {
        send(["type": fixture.greetingType, "ha_version": fixture.version], context: context)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.opcode == .text, frame.maskKey != nil, frame.fin,
            let request = try? JSONSerialization.jsonObject(with: Data(frame.unmaskedData.readableBytesView))
                as? [String: Any]
        else {
            context.close(promise: nil)
            return
        }
        if let result = fixture.response(to: request) { send(result, context: context) }
    }

    private func send(_ object: [String: Any], context: ChannelHandlerContext) {
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            if fixture.fragmentResponses {
                let midpoint = data.count / 2
                var first = context.channel.allocator.buffer(capacity: midpoint)
                first.writeBytes(data.prefix(midpoint))
                var second = context.channel.allocator.buffer(capacity: data.count - midpoint)
                second.writeBytes(data.dropFirst(midpoint))
                context.write(wrapOutboundOut(WebSocketFrame(fin: false, opcode: .text, data: first)), promise: nil)
                context.writeAndFlush(
                    wrapOutboundOut(WebSocketFrame(fin: true, opcode: .continuation, data: second)),
                    promise: nil)
                return
            }
            var buffer = context.channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            context.writeAndFlush(
                wrapOutboundOut(WebSocketFrame(fin: true, opcode: .text, data: buffer)),
                promise: nil)
        } catch {
            context.fireErrorCaught(error)
        }
    }
}

final class CoreSupervisorControlTests: XCTestCase {
    private func withFixture(
        _ fixture: ControlFixture,
        body: (URL, ControlFixture) async throws -> Void
    ) async throws {
        let directory = URL(fileURLWithPath: "/tmp/macha-control-\(UUID().uuidString.lowercased().prefix(8))")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let socket = directory.appendingPathComponent("core.sock")
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listener = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            if fixture.disconnectOnConnect() { return channel.close() }
            let upgrader = NIOWebSocketServerUpgrader(
                shouldUpgrade: { channel, _ in
                    channel.eventLoop.makeSucceededFuture(HTTPHeaders())
                },
                upgradePipelineHandler: { channel, _ in
                    channel.pipeline.addHandler(ControlFixtureFrames(fixture))
                })
            return channel.pipeline.configureHTTPServerPipeline(
                withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
            )
        }.bind(unixDomainSocketPath: socket.path).get()
        do {
            try await body(socket, fixture)
            try await listener.close().get()
            try await group.shutdownGracefully()
            try FileManager.default.removeItem(at: directory)
        } catch {
            let original = error
            try await listener.close().get()
            try await group.shutdownGracefully()
            try FileManager.default.removeItem(at: directory)
            throw original
        }
    }

    func testStartupRetriesRelayDisconnectBeforeCoreIsReady() async throws {
        try await withFixture(ControlFixture(earlyDisconnects: 2)) { socket, fixture in
            _ = try await CoreSupervisorControl.run(
                socket: socket,
                request: Data(#"{"operation":"wait_running"}"#.utf8), timeoutSeconds: 10)
            XCTAssertEqual(fixture.commands().compactMap { $0["type"] as? String }, ["get_config"])
        }
    }

    func testStartupRetryStopsAtDeadline() async throws {
        try await withFixture(ControlFixture(earlyDisconnects: 100)) { socket, fixture in
            do {
                _ = try await CoreSupervisorControl.run(
                    socket: socket,
                    request: Data(#"{"operation":"wait_running"}"#.utf8), timeoutSeconds: 2)
                XCTFail("Repeated early disconnects must time out")
            } catch CoreSupervisorControlError.timedOut {}
            XCTAssertTrue(fixture.commands().isEmpty)
        }
    }

    func testFragmentedMessagesAndRejectedGreeting() async throws {
        try await withFixture(ControlFixture(fragmentResponses: true)) { socket, _ in
            _ = try await CoreSupervisorControl.run(
                socket: socket,
                request: Data(#"{"operation":"initialize_backup"}"#.utf8))
        }
        try await withFixture(ControlFixture(greetingType: "auth_required")) { socket, fixture in
            do {
                _ = try await CoreSupervisorControl.run(
                    socket: socket,
                    request: Data(#"{"operation":"wait_running"}"#.utf8), timeoutSeconds: 2)
                XCTFail("An unauthenticated greeting must be rejected")
            } catch CoreSupervisorControlError.rejected {}
            XCTAssertTrue(fixture.commands().isEmpty)
        }
    }

    func testInitializesBackupAndPreservesExistingSelection() async throws {
        try await withFixture(ControlFixture()) { socket, fixture in
            _ = try await CoreSupervisorControl.run(
                socket: socket,
                request: Data(#"{"operation":"initialize_backup"}"#.utf8))
            let commands = fixture.commands()
            XCTAssertEqual(
                commands.compactMap { $0["type"] as? String },
                [
                    "get_config", "backup/agents/info", "backup/config/info",
                    "backup/config/update", "backup/config/info",
                ])
            XCTAssertEqual(commands.compactMap { $0["id"] as? Int }, [1, 2, 3, 4, 5])
        }
        try await withFixture(ControlFixture(selection: ["hassio.local"])) { socket, fixture in
            _ = try await CoreSupervisorControl.run(
                socket: socket,
                request: Data(#"{"operation":"initialize_backup"}"#.utf8))
            XCTAssertFalse(fixture.commands().contains { $0["type"] as? String == "backup/config/update" })
        }
        try await withFixture(ControlFixture(selection: ["other.agent"])) { socket, fixture in
            do {
                _ = try await CoreSupervisorControl.run(
                    socket: socket,
                    request: Data(#"{"operation":"initialize_backup"}"#.utf8))
                XCTFail("Existing selection must not be overwritten")
            } catch CoreSupervisorControlError.existingBackupSelection {}
            XCTAssertFalse(fixture.commands().contains { $0["type"] as? String == "backup/config/update" })
        }
    }

    func testBackupEventsAndIngressUserUsePrivateSocket() async throws {
        try await withFixture(ControlFixture()) { socket, fixture in
            for operation in ["start", "end", "wait_running"] {
                let request = try JSONSerialization.data(withJSONObject: ["operation": operation])
                _ = try await CoreSupervisorControl.run(socket: socket, request: request)
            }
            _ = try await CoreSupervisorControl.run(
                socket: socket,
                request: Data(#"{"operation":"event","data":{"event":"job","data":{"done":true}}}"#.utf8))
            let result = try await CoreSupervisorControl.run(
                socket: socket,
                request: Data(#"{"operation":"ingress_user","user_id":"user-1"}"#.utf8))
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: result) as? [String: Any])
            let user = try XCTUnwrap(object["user"] as? [String: Any])
            XCTAssertEqual(user["id"] as? String, "user-1")
            XCTAssertEqual(user["group_ids"] as? [String], ["system-admin"])
            let absent = try await CoreSupervisorControl.run(
                socket: socket,
                request: Data(#"{"operation":"ingress_user","user_id":"missing"}"#.utf8))
            let absentObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: absent) as? [String: Any])
            XCTAssertTrue(absentObject["user"] is NSNull)
            XCTAssertEqual(
                fixture.commands().compactMap { $0["type"] as? String },
                [
                    "backup/start", "backup/end", "get_config", "supervisor/event",
                    "config/auth/list", "config/auth/list",
                ])
        }
    }

    func testRejectsWrongVersionIDsAndFailedCommands() async throws {
        for fixture in [
            ControlFixture(version: "unsupported"), ControlFixture(version: "2026.11.9"),
            ControlFixture(wrongID: true), ControlFixture(reject: "backup/start"),
        ] {
            try await withFixture(fixture) { socket, _ in
                do {
                    _ = try await CoreSupervisorControl.run(
                        socket: socket,
                        request: Data(#"{"operation":"start"}"#.utf8))
                    XCTFail("Invalid or rejected response must fail")
                } catch is CoreSupervisorControlError {}
            }
        }
        try await withFixture(ControlFixture(version: "2026.12.5")) { socket, _ in
            _ = try await CoreSupervisorControl.run(
                socket: socket,
                request: Data(#"{"operation":"start"}"#.utf8))
        }
    }

    func testTimeoutAndCancellationCloseConnection() async throws {
        try await withFixture(ControlFixture(respond: false)) { socket, _ in
            do {
                _ = try await CoreSupervisorControl.run(
                    socket: socket,
                    request: Data(#"{"operation":"start"}"#.utf8), timeoutSeconds: 1)
                XCTFail("Unresponsive Core must time out")
            } catch CoreSupervisorControlError.timedOut {}
            let task = Task {
                try await CoreSupervisorControl.run(
                    socket: socket,
                    request: Data(#"{"operation":"start"}"#.utf8))
            }
            try await Task.sleep(for: .milliseconds(50))
            task.cancel()
            do {
                _ = try await task.value
                XCTFail("Cancellation must interrupt the command")
            } catch is CancellationError {}
        }
    }

    func testRejectsInvalidRequestBeforeConnecting() async throws {
        for request in [
            Data(#"{"operation":"unknown"}"#.utf8),
            Data(repeating: 0, count: 65_537),
        ] {
            do {
                _ = try await CoreSupervisorControl.run(
                    socket: URL(fileURLWithPath: "/tmp/not-a-socket"),
                    request: request)
                XCTFail("Invalid request must fail")
            } catch CoreSupervisorControlError.invalidRequest {}
        }
    }
}
