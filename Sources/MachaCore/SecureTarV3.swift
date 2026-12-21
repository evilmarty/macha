import Clibsodium
import Foundation

enum SecureTarV3 {
    static func rootKey(password: String, salt: [UInt8]) -> [UInt8]? {
        guard salt.count == 16 else { return nil }
        var root = [UInt8](repeating: 0, count: 32)
        let result = password.withCString { bytes in
            crypto_pwhash(
                &root, UInt64(root.count), bytes, UInt64(password.utf8.count),
                salt, 8, 16 * 1024 * 1024, crypto_pwhash_alg_argon2id13())
        }
        guard result == 0 else {
            root.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) }
            return nil
        }
        return root
    }

    static func derive(root: [UInt8], salt: [UInt8]) -> [UInt8]? {
        guard root.count == 32, salt.count == 16 else { return nil }
        var output = [UInt8](repeating: 0, count: 32)
        let personal = Array("SecureTarv3".utf8) + [UInt8](repeating: 0, count: 5)
        guard
            crypto_generichash_blake2b_salt_personal(
                &output, output.count, nil, 0,
                root, root.count, salt, personal) == 0
        else {
            output.withUnsafeMutableBytes { sodium_memzero($0.baseAddress, $0.count) }
            return nil
        }
        return output
    }
}
