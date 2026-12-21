import Clibsodium
import Foundation

// Writes a SecureTar v3 member to a seekable sink without storing plaintext.
final class SecureTarWriter {
    enum Error: LocalizedError {
        case encryptionFailed
        case alreadyFinished

        var errorDescription: String? {
            switch self {
            case .encryptionFailed: "The backup could not be encrypted."
            case .alreadyFinished: "The encrypted backup stream is already finished."
            }
        }
    }

    private let write: (Data) throws -> Void
    private let patchSize: (UInt64) throws -> Void
    private var state = crypto_secretstream_xchacha20poly1305_state()
    private var buffer = Data()
    private var size: UInt64 = 0
    private var finished = false
    private let chunkSize = 1024 * 1024

    init(
        password: String, write: @escaping (Data) throws -> Void,
        patchSize: @escaping (UInt64) throws -> Void
    ) throws {
        guard sodium_init() >= 0 else { throw Error.encryptionFailed }
        self.write = write
        self.patchSize = patchSize
        var rootSalt = [UInt8](repeating: 0, count: 16)
        var validationSalt = [UInt8](repeating: 0, count: 16)
        var keySalt = [UInt8](repeating: 0, count: 16)
        randombytes_buf(&rootSalt, rootSalt.count)
        randombytes_buf(&validationSalt, validationSalt.count)
        randombytes_buf(&keySalt, keySalt.count)
        guard var root = SecureTarV3.rootKey(password: password, salt: rootSalt) else {
            throw Error.encryptionFailed
        }
        defer { root.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) } }
        guard var validation = SecureTarV3.derive(root: root, salt: validationSalt) else {
            throw Error.encryptionFailed
        }
        defer { validation.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) } }
        guard var key = SecureTarV3.derive(root: root, salt: keySalt) else { throw Error.encryptionFailed }
        defer { key.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) } }
        var streamHeader = [UInt8](repeating: 0, count: 24)
        guard crypto_secretstream_xchacha20poly1305_init_push(&state, &streamHeader, key) == 0 else {
            throw Error.encryptionFailed
        }
        var header = Data("SecureTar".utf8)
        header.append(3)
        header.append(contentsOf: repeatElement(0, count: 22))
        header.append(contentsOf: rootSalt + validationSalt + validation + keySalt + streamHeader)
        try write(header)
    }

    deinit {
        sodium_memzero(&state, MemoryLayout.size(ofValue: state))
        buffer.resetBytes(in: 0..<buffer.count)
    }

    func append(_ data: Data) throws {
        guard !finished else { throw Error.alreadyFinished }
        let (nextSize, overflow) = size.addingReportingOverflow(UInt64(data.count))
        guard !overflow else { throw Error.encryptionFailed }
        size = nextSize
        var position = data.startIndex
        while position < data.endIndex {
            try Task.checkCancellation()
            if buffer.count == chunkSize { try emit(final: false) }
            let count = min(chunkSize - buffer.count, data.distance(from: position, to: data.endIndex))
            let end = data.index(position, offsetBy: count)
            buffer.append(contentsOf: data[position..<end])
            position = end
        }
    }

    func finish() throws {
        guard !finished else { throw Error.alreadyFinished }
        try Task.checkCancellation()
        try emit(final: true)
        try patchSize(size)
        finished = true
    }

    private func emit(final: Bool) throws {
        var encrypted = Data(count: buffer.count + 17)
        var length: UInt64 = 0
        let result = buffer.withUnsafeBytes { input in
            encrypted.withUnsafeMutableBytes { output in
                crypto_secretstream_xchacha20poly1305_push(
                    &state, output.bindMemory(to: UInt8.self).baseAddress, &length,
                    input.bindMemory(to: UInt8.self).baseAddress, UInt64(buffer.count),
                    nil, 0,
                    final
                        ? crypto_secretstream_xchacha20poly1305_tag_final()
                        : crypto_secretstream_xchacha20poly1305_tag_message())
            }
        }
        guard result == 0, length == encrypted.count else { throw Error.encryptionFailed }
        try write(encrypted)
        buffer.resetBytes(in: 0..<buffer.count)
        buffer.removeAll(keepingCapacity: true)
    }

}
