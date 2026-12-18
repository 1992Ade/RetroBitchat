//
// Ed25519.swift
// BitchatCore (RetroBitchat)
//
// Signatures Ed25519 (RFC 8032) via Monocypher, pour signer et vérifier les
// paquets (announce, messages publics). Compatible avec
// CryptoKit.Curve25519.Signing utilisé par bitchat.
//

import Foundation
import CMonocypher

struct Ed25519PublicKey: Equatable {
    let rawRepresentation: Data

    init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == 32 else { throw NoiseCryptoError.invalidKeyLength }
        self.rawRepresentation = Data(rawRepresentation)
    }

    func isValidSignature(_ signature: Data, for message: Data) -> Bool {
        guard signature.count == 64 else { return false }
        let status: Int32 = signature.withUnsafeBytes { s in
            rawRepresentation.withUnsafeBytes { pk in
                message.withUnsafeBytes { m in
                    crypto_ed25519_check(s.bindMemory(to: UInt8.self).baseAddress,
                                         pk.bindMemory(to: UInt8.self).baseAddress,
                                         m.bindMemory(to: UInt8.self).baseAddress, message.count)
                }
            }
        }
        return status == 0
    }
}

struct Ed25519PrivateKey {
    /// Graine de 32 octets (même encodage que CryptoKit `rawRepresentation`).
    let rawRepresentation: Data
    let publicKey: Ed25519PublicKey
    private let secretKey: [UInt8]   // 64 octets (graine + clé publique), format Monocypher

    init() {
        try! self.init(rawRepresentation: CCRandom.bytes(32))
    }

    init(rawRepresentation seed: Data) throws {
        guard seed.count == 32 else { throw NoiseCryptoError.invalidKeyLength }
        var seedCopy = [UInt8](seed)          // Monocypher efface la graine qu'on lui passe
        var sk = [UInt8](repeating: 0, count: 64)
        var pk = [UInt8](repeating: 0, count: 32)
        crypto_ed25519_key_pair(&sk, &pk, &seedCopy)
        self.rawRepresentation = Data(seed)
        self.secretKey = sk
        self.publicKey = try Ed25519PublicKey(rawRepresentation: Data(pk))
    }

    func signature(for message: Data) -> Data {
        var sig = [UInt8](repeating: 0, count: 64)
        message.withUnsafeBytes { m in
            crypto_ed25519_sign(&sig, secretKey,
                                m.bindMemory(to: UInt8.self).baseAddress, message.count)
        }
        return Data(sig)
    }
}
