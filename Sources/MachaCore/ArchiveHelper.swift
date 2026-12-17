import Containerization
import Foundation

enum ArchiveHelper {
    static let supportedImageDigest = "sha256:4003b64579a9a0a585f141ae49a4213d92fa808af47813c8ea7f40bffeba824f"

    private struct Input: ReaderStream {
        let data: Data

        func stream() -> AsyncStream<Data> {
            let (stream, continuation) = AsyncStream<Data>.makeStream()
            continuation.yield(data)
            continuation.finish()
            return stream
        }
    }

    enum Error: LocalizedError {
        case requestTooLarge
        case unsupportedImage
        case validationOutputTooLarge

        var errorDescription: String? {
            switch self {
            case .requestTooLarge: "The backup archive request is too large."
            case .unsupportedImage: "This Home Assistant image is not supported for Supervisor backups."
            case .validationOutputTooLarge: "The backup validation output is too large."
            }
        }
    }

    final class ValidationOutput: Writer, @unchecked Sendable {
        private let lock = NSLock()
        private let maximumSize: Int
        private var value = Data()

        init(maximumSize: Int = 4096) {
            self.maximumSize = maximumSize
        }

        func write(_ data: Data) throws {
            lock.lock()
            defer { lock.unlock() }
            guard data.count <= maximumSize - value.count else { throw Error.validationOutputTooLarge }
            value.append(data)
        }

        func close() throws {}

        func data() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    static func source() throws -> String {
        try source(named: "ArchiveHelper")
    }

    static func restoreValidatorSource() throws -> String {
        try source(named: "RestoreValidator")
    }

    static func coreControlSource() throws -> String {
        try source(named: "CoreControl")
    }

    static func restoreSource() throws -> String {
        try source(named: "RestoreHelper")
    }

    static func metadataSource() throws -> String {
        try source(named: "BackupMetadata")
    }

    private static func source(named name: String) throws -> String {
        guard let url = Bundle.module.url(forResource: name, withExtension: "py") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    // The caller must launch this in a separate guest created from the checked image,
    // with a read-only live configuration mount and a private output mount.
    // The caller must bracket this process with Core's backup hooks.
    static func process(imageDigest: String, request: Data,
                        output: any Writer, errors: any Writer) throws -> LinuxProcessConfiguration {
        try process(imageDigest: imageDigest, request: request, output: output, errors: errors,
                    source: source())
    }

    // The archive must be an immutable private per-job mount in a separate guest.
    static func restoreValidationProcess(imageDigest: String, request: Data,
                                         output: any Writer, errors: any Writer) throws -> LinuxProcessConfiguration {
        try process(imageDigest: imageDigest, request: request, output: output, errors: errors,
                    source: restoreValidatorSource())
    }

    // The guest must run Core with the private Supervisor socket at /tmp/macha-core.sock.
    static func coreControlProcess(imageDigest: String, request: Data,
                                   output: any Writer, errors: any Writer) throws -> LinuxProcessConfiguration {
        try process(imageDigest: imageDigest, request: request, output: output, errors: errors,
                    source: coreControlSource())
    }

    // The candidate is isolated and writable; the already validated archive
    // is an immutable read-only mount in a separate guest.
    static func restoreProcess(imageDigest: String, request: Data,
                               output: any Writer, errors: any Writer) throws -> LinuxProcessConfiguration {
        try process(imageDigest: imageDigest, request: request, output: output, errors: errors,
                    source: restoreSource())
    }

    static func metadataProcess(imageDigest: String, output: any Writer,
                                errors: any Writer) throws -> LinuxProcessConfiguration {
        try process(imageDigest: imageDigest, request: Data(), output: output, errors: errors,
                    source: metadataSource())
    }

    private static func process(imageDigest: String, request: Data, output: any Writer,
                                errors: any Writer, source: String) throws -> LinuxProcessConfiguration {
        guard imageDigest == supportedImageDigest else { throw Error.unsupportedImage }
        guard request.count <= 64 * 1024 else { throw Error.requestTooLarge }
        var configuration = LinuxProcessConfiguration()
        configuration.arguments = ["/usr/local/bin/python3", "-I", "-c", source]
        configuration.stdin = Input(data: request)
        configuration.stdout = output
        configuration.stderr = errors
        return configuration
    }
}
