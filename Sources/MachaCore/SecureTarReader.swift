import Clibsodium
import CommonCrypto
import CryptoKit
import Foundation

// Reads one SecureTar member without writing its plaintext to disk.
final class SecureTarReader {
    enum Error: LocalizedError {
        case invalidEncryption
        case invalidPassword

        var errorDescription: String? {
            switch self {
            case .invalidEncryption: "The encrypted backup is invalid or incomplete."
            case .invalidPassword: "The backup password is incorrect."
            }
        }
    }

    private let readSource: (Int) throws -> Data
    private var remaining: Int64
    private var aes: CCCryptorRef?
    private var stream = crypto_secretstream_xchacha20poly1305_state()
    private var secretstream = false
    private var plaintextRemaining: UInt64 = 0
    private var finished = false
    var isLegacy: Bool { !secretstream }

    init(size: Int64, password: String, read: @escaping (Int) throws -> Data) throws {
        guard size >= 16, sodium_init() >= 0 else { throw Error.invalidEncryption }
        self.remaining = size
        self.readSource = read
        let first = try readExactly(16)
        let bytes = [UInt8](first)
        if first.prefix(9) == Data("SecureTar".utf8) {
            guard bytes[10..<16].allSatisfy({ $0 == 0 }), bytes[9] == 2 || bytes[9] == 3 else {
                throw Error.invalidEncryption
            }
            let metadata = [UInt8](try readExactly(16))
            let plainSize = metadata.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            if bytes[9] == 3 {
                let initialization = [UInt8](try readExactly(104))
                try startSecretStream(password: password, initialization: initialization, size: plainSize)
                return
            }
            try startAES(password: password, salt: [UInt8](try readExactly(16)))
        } else {
            try startAES(password: password, salt: bytes)
        }
        guard remaining >= 16, remaining % 16 == 0 else { throw Error.invalidEncryption }
    }

    deinit {
        if let aes { CCCryptorRelease(aes) }
        sodium_memzero(&stream, MemoryLayout.size(ofValue: stream))
    }

    func next() throws -> Data? {
        try Task.checkCancellation()
        if finished { return nil }
        if secretstream {
            let plainCount = Int(min(plaintextRemaining, 1024 * 1024))
            let ciphertext = try readExactly(plainCount + 17)
            var output = [UInt8](repeating: 0, count: plainCount)
            var length: UInt64 = 0
            var tag: UInt8 = 0
            let result = ciphertext.withUnsafeBytes { input in
                output.withUnsafeMutableBufferPointer { output in
                    crypto_secretstream_xchacha20poly1305_pull(
                        &stream, output.baseAddress, &length, &tag,
                        input.bindMemory(to: UInt8.self).baseAddress, UInt64(ciphertext.count), nil, 0)
                }
            }
            guard result == 0, length == plainCount else { throw Error.invalidEncryption }
            plaintextRemaining -= UInt64(plainCount)
            let final = tag == crypto_secretstream_xchacha20poly1305_tag_final()
            guard final == (plaintextRemaining == 0), !final || remaining == 0 else {
                throw Error.invalidEncryption
            }
            finished = final
            return Data(output)
        }

        let ciphertext = try readExactly(Int(min(remaining, 1024 * 1024)))
        var output = Data(count: ciphertext.count + 16)
        var length = 0
        let status = ciphertext.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { destination in
                CCCryptorUpdate(aes, input.baseAddress, ciphertext.count,
                                destination.baseAddress, destination.count, &length)
            }
        }
        guard status == kCCSuccess, length == ciphertext.count else { throw Error.invalidEncryption }
        output.count = length
        if remaining == 0 {
            guard let last = output.last, (1...16).contains(last),
                  output.suffix(Int(last)).allSatisfy({ $0 == last }) else { throw Error.invalidEncryption }
            output.removeLast(Int(last))
            var finalLength = 0
            var final = [UInt8](repeating: 0, count: 16)
            guard CCCryptorFinal(aes, &final, final.count, &finalLength) == kCCSuccess, finalLength == 0 else {
                throw Error.invalidEncryption
            }
            finished = true
        }
        return output
    }

    private func readExactly(_ count: Int) throws -> Data {
        guard count >= 0, Int64(count) <= remaining else { throw Error.invalidEncryption }
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            try Task.checkCancellation()
            let chunk = try readSource(count - result.count)
            guard !chunk.isEmpty, chunk.count <= count - result.count else { throw Error.invalidEncryption }
            result.append(chunk)
        }
        remaining -= Int64(count)
        return result
    }

    private func startAES(password: String, salt: [UInt8]) throws {
        var hash = Data(password.utf8)
        for _ in 0..<100 { hash = Data(SHA256.hash(data: hash)) }
        let key = Data(hash.prefix(16))
        hash = key + Data(salt)
        for _ in 0..<100 { hash = Data(SHA256.hash(data: hash)) }
        let iv = Data(hash.prefix(16))
        let status = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress, &aes)
            }
        }
        guard status == kCCSuccess else { throw Error.invalidEncryption }
    }

    private func startSecretStream(password: String, initialization: [UInt8], size: UInt64) throws {
        let chunks = max(UInt64(1), size / 1_048_576 + (size % 1_048_576 == 0 ? 0 : 1))
        let (overhead, overflow1) = chunks.multipliedReportingOverflow(by: 17)
        let (ciphertextSize, overflow2) = size.addingReportingOverflow(overhead)
        guard !overflow1, !overflow2, ciphertextSize == UInt64(remaining) else {
            throw Error.invalidEncryption
        }
        var root = [UInt8](repeating: 0, count: 32)
        defer { root.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) } }
        let salt = Array(initialization[0..<16])
        let result = password.withCString { passwordBytes in
            crypto_pwhash(&root, UInt64(root.count), passwordBytes, UInt64(password.utf8.count),
                          salt, 8, 16 * 1024 * 1024, crypto_pwhash_alg_argon2id13())
        }
        guard result == 0 else { throw Error.invalidEncryption }
        var validation = try derive(root: root, salt: Array(initialization[16..<32]))
        defer { validation.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) } }
        let expected = Array(initialization[32..<64])
        guard sodium_memcmp(validation, expected, validation.count) == 0 else { throw Error.invalidPassword }
        var key = try derive(root: root, salt: Array(initialization[64..<80]))
        defer { key.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) } }
        let header = Array(initialization[80..<104])
        guard crypto_secretstream_xchacha20poly1305_init_pull(&stream, header, key) == 0 else {
            throw Error.invalidEncryption
        }
        secretstream = true
        plaintextRemaining = size
    }

    private func derive(root: [UInt8], salt: [UInt8]) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 32)
        let personal = Array("SecureTarv3".utf8) + [UInt8](repeating: 0, count: 5)
        guard crypto_generichash_blake2b_salt_personal(&output, output.count, nil, 0,
                                                       root, root.count, salt, personal) == 0 else {
            throw Error.invalidEncryption
        }
        return output
    }
}
