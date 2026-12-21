import Darwin
import Foundation
import os

enum PulseAudioConfigFiles {
    static let guestSocketPath = "/run/audio/pulse.sock"
    static let guestPulseClientConfPath = "/etc/pulse/client.conf"
    static let guestAsoundConfPath = "/etc/asound.conf"

    static func pulseClientConf(defaultSink: String?, defaultSource: String?) -> String {
        var lines = [
            "default-server = unix:\(guestSocketPath)",
            "autospawn = no",
            "enable-shm = no",
        ]
        if let defaultSink, !defaultSink.isEmpty {
            lines.append("default-sink = \(defaultSink)")
        }
        if let defaultSource, !defaultSource.isEmpty {
            lines.append("default-source = \(defaultSource)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func asoundConf() -> String {
        """
        pcm.!default {
          type pulse
          fallback "sysdefault"
          hint {
            show on
            description "Default ALSA Output (currently PulseAudio Sound Server)"
          }
        }
        ctl.!default {
          type pulse
          fallback "sysdefault"
        }
        """ + "\n"
    }
}

enum PulseAudioBridgeError: LocalizedError, Sendable {
    case socketPathTooLong(String)
    case socketCreationFailed(Int32)
    case bindFailed(String, Int32)
    case listenFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            "PulseAudio socket path exceeds Unix domain socket limit: \(path)."
        case .socketCreationFailed(let code):
            "Failed to create PulseAudio socket: \(String(cString: strerror(code)))."
        case .bindFailed(let path, let code):
            "Failed to bind PulseAudio socket at \(path): \(String(cString: strerror(code)))."
        case .listenFailed(let code):
            "Failed to listen on PulseAudio socket: \(String(cString: strerror(code)))."
        }
    }
}

final class PulseAudioBridge: @unchecked Sendable {
    private static let maxProtocolVersion: UInt32 = 32
    private static let invalidIndex: UInt32 = 0xFFFF_FFFF

    private let socketURL: URL
    private let defaultSinkProfile: String?
    private let defaultSourceProfile: String?
    private let enumerateAudio: @Sendable () -> HostAudioDeviceSnapshot
    private let outputBackend: any AudioOutputBackend
    private let inputBackend: any AudioInputBackend
    private let queue = DispatchQueue(label: "macha.pulseaudio.bridge")

    private struct ServerState {
        var listenFD: Int32 = -1
        var acceptSource: DispatchSourceRead?
        var clients: [UInt32: PulseAudioClientSession] = [:]
        var nextClientID: UInt32 = 1
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(initialState: ServerState())

    init(
        socketURL: URL,
        defaultSinkProfile: String? = nil,
        defaultSourceProfile: String? = nil,
        enumerateAudio: @escaping @Sendable () -> HostAudioDeviceSnapshot = { HostAudioDevices.discover() },
        outputBackend: any AudioOutputBackend = CoreAudioOutputBackend(),
        inputBackend: any AudioInputBackend = CoreAudioInputBackend()
    ) {
        self.socketURL = socketURL
        self.defaultSinkProfile = defaultSinkProfile
        self.defaultSourceProfile = defaultSourceProfile
        self.enumerateAudio = enumerateAudio
        self.outputBackend = outputBackend
        self.inputBackend = inputBackend
    }

    deinit {
        stop()
    }

    func start() throws {
        let path = socketURL.path
        var addr = sockaddr_un()
        let maxPathLength = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxPathLength else {
            throw PulseAudioBridgeError.socketPathTooLong(path)
        }

        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw PulseAudioBridgeError.socketCreationFailed(errno)
        }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxPathLength) { dst in
                _ = path.withCString { src in
                    strncpy(dst, src, maxPathLength - 1)
                }
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                Darwin.bind(fd, sockAddr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw PulseAudioBridgeError.bindFailed(path, code)
        }

        _ = chmod(path, 0o600)

        guard Darwin.listen(fd, 16) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw PulseAudioBridgeError.listenFailed(code)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        state.withLock { s in
            s.listenFD = fd
            s.acceptSource = source
            s.stopped = false
        }
        source.resume()
    }

    func stop() {
        let (acceptSource, clients): (DispatchSourceRead?, [PulseAudioClientSession]) = state.withLock { s in
            if s.stopped { return (nil, []) }
            s.stopped = true
            let src = s.acceptSource
            s.acceptSource = nil
            s.listenFD = -1
            let active = Array(s.clients.values)
            s.clients.removeAll()
            return (src, active)
        }
        acceptSource?.cancel()
        for client in clients {
            client.close()
        }
        unlink(socketURL.path)
    }

    private func acceptPendingConnections() {
        while true {
            let listenFD = state.withLock { $0.listenFD }
            guard listenFD >= 0 else { return }
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                return
            }
            var one: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
            }

            let clientID = state.withLock { s -> UInt32 in
                let id = s.nextClientID
                s.nextClientID &+= 1
                return id
            }
            let session = PulseAudioClientSession(
                id: clientID,
                fd: clientFD,
                queue: queue,
                defaultSinkProfile: defaultSinkProfile,
                defaultSourceProfile: defaultSourceProfile,
                enumerateAudio: enumerateAudio,
                outputBackend: outputBackend,
                inputBackend: inputBackend,
                onClose: { [weak self] id in
                    self?.state.withLock { _ = $0.clients.removeValue(forKey: id) }
                }
            )
            let shouldStart = state.withLock { s -> Bool in
                guard !s.stopped else { return false }
                s.clients[clientID] = session
                return true
            }
            if shouldStart {
                session.start()
            } else {
                session.close()
            }
        }
    }
}
