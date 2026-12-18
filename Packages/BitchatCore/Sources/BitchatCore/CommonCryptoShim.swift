//
// CommonCryptoShim.swift
// BitchatCore (RetroBitchat)
//
// Remplace les usages CryptoKit (iOS 13+) de la couche protocole par
// CommonCrypto / Security, disponibles sur iOS 12. Noms préfixés pour
// ne pas entrer en conflit avec CryptoKit dans les tests (hôte macOS).
//

import Foundation
import CommonCrypto
import Security

/// Clé symétrique minimale (équivalent de CryptoKit.SymmetricKey).
struct CCKey {
    let data: Data
    init(data: Data) { self.data = data }
    func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try data.withUnsafeBytes(body)
    }
}

enum CCHMAC {
    /// HMAC-SHA256(key, message)
    static func authenticationCode(for message: Data, using key: CCKey) -> Data {
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        key.data.withUnsafeBytes { k in
            message.withUnsafeBytes { m in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), k.baseAddress, key.data.count,
                       m.baseAddress, message.count, &mac)
            }
        }
        return Data(mac)
    }
}

enum CCHKDF {
    /// HKDF-SHA256 (RFC 5869). Sans sel, comme CryptoKit : sel = 32 octets nuls.
    static func deriveKey(inputKeyMaterial: CCKey, salt: Data = Data(), info: Data, outputByteCount: Int) -> CCKey {
        let hashLen = Int(CC_SHA256_DIGEST_LENGTH)
        let effectiveSalt = salt.isEmpty ? Data(repeating: 0, count: hashLen) : salt
        let prk = CCHMAC.authenticationCode(for: inputKeyMaterial.data, using: CCKey(data: effectiveSalt))
        var okm = Data()
        var previous = Data()
        var counter: UInt8 = 1
        while okm.count < outputByteCount {
            var block = previous
            block.append(info)
            block.append(counter)
            previous = CCHMAC.authenticationCode(for: block, using: CCKey(data: prk))
            okm.append(previous)
            counter &+= 1
        }
        return CCKey(data: okm.prefix(outputByteCount))
    }
}

enum CCRandom {
    /// Octets issus du CSPRNG système.
    static func bytes(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        var out = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &out)
        precondition(status == errSecSuccess, "SecRandomCopyBytes a échoué")
        return Data(out)
    }
}
