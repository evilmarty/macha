import Containerization
import Foundation

enum SupervisedCoreConfiguration {
    static let supervisorSocket = "/tmp/macha-supervisor.sock"
    static let coreSocket = "/tmp/macha-core.sock"

    // The host socket must be private and remain available for the VM lifetime.
    static func apply(
        to config: inout LinuxContainer.Configuration, hostSocket: URL, coreHostSocket: URL,
        gateway: String, imageDigest: String, initializing: Bool
    ) throws {
        guard imageDigest == ArchiveHelper.supportedImageDigest else { throw ArchiveHelper.Error.unsupportedImage }
        guard !config.process.arguments.isEmpty else { throw RuntimeError.imageConfiguration }
        let keys = ["SUPERVISOR", "SUPERVISOR_TOKEN", "SUPERVISOR_SOCKET",
                    "SUPERVISOR_CORE_API_SOCKET", "HA_DUPLICATE_LOG_FILE", "SETUP_PORT"]
        config.process.environmentVariables.removeAll { item in
            keys.contains { item.hasPrefix($0 + "=") }
        }
        config.process.environmentVariables += [
            "SUPERVISOR=\(gateway)",
            "SUPERVISOR_SOCKET=\(supervisorSocket)",
            "SUPERVISOR_CORE_API_SOCKET=\(coreSocket)",
            "HA_DUPLICATE_LOG_FILE=1",
            "SETUP_PORT=8123"
        ]
        config.sockets.append(UnixSocketConfiguration(
            source: hostSocket, destination: URL(fileURLWithPath: supervisorSocket),
            permissions: .init(rawValue: 0o600), direction: .into
        ))
        config.sockets.append(UnixSocketConfiguration(
            source: URL(fileURLWithPath: coreSocket), destination: coreHostSocket,
            permissions: .init(rawValue: 0o600), direction: .outOf
        ))
        if initializing {
            config.process.capabilities.inheritable.removeAll { $0 == .netAdmin }
            config.process.capabilities.ambient.removeAll { $0 == .netAdmin }
            config.process.arguments = ["/usr/local/bin/python3", "-c", """
                import ctypes, os, pathlib, subprocess, sys
                links = [p.name for p in pathlib.Path('/sys/class/net').iterdir() if p.name != 'lo']
                if len(links) != 1:
                    raise RuntimeError('Unexpected guest network interfaces')
                subprocess.run(['/sbin/ip', 'link', 'set', 'dev', links[0], 'down'], check=True)
                libc = ctypes.CDLL(None, use_errno=True)
                if libc.prctl(24, 12, 0, 0, 0) != 0:
                    raise OSError(ctypes.get_errno(), 'Unable to drop CAP_NET_ADMIN')
                os.execvp(sys.argv[1], sys.argv[1:])
                """] + config.process.arguments
            if !config.process.capabilities.bounding.contains(.netAdmin) {
                config.process.capabilities.bounding.append(.netAdmin)
            }
            if !config.process.capabilities.effective.contains(.netAdmin) {
                config.process.capabilities.effective.append(.netAdmin)
            }
            if !config.process.capabilities.permitted.contains(.netAdmin) {
                config.process.capabilities.permitted.append(.netAdmin)
            }
        }
    }
}
