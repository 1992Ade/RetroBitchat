//
// NoiseCrypto.swift
// BitchatCore (RetroBitchat)
//
// Primitives de Noise_XX_25519_ChaChaPoly_SHA256 pour iOS 12, sans CryptoKit :
//   - X25519 et ChaCha20-Poly1305 (RFC 8439) : Monocypher (C, BSD-2/CC0)
//   - SHA-256 et HMAC-SHA256 : CommonCrypto (voir CommonCryptoShim.swift)
// Les noms imitent l'API CryptoKit utilisée par bitchat, pour que le code
// Noise porté reste proche de l'original.
//

import Foundation
import CMonocypher

enum NoiseCryptoError: Error {
    case invalidKeyLength
    case invalidNonceLength
    case weakSharedSecret
    case authenticationFailure
}

// MARK: - X25519

/// Clé publique X25519 (32 octets, encodage RFC 7748).
struct X25519PublicKey: Equatable {
    let rawRepresentation: Data

    init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == 32 else { throw NoiseCryptoError.invalidKeyLength }
        self.rawRepresentation = Data(rawRepresentation)
    }
}

/// Clé privée X25519 (32 octets).
struct X25519PrivateKey {
    let rawRepresentation: Data

    /// Nouvelle clé aléatoire (CSPRNG système).
    init() {
        self.rawRepresentation = CCRandom.bytes(32)
    }

    init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == 32 else { throw NoiseCryptoError.invalidKeyLength }
        self.rawRepresentation = Data(rawRepresentation)
    }

    var publicKey: X25519PublicKey {
        var pub = [UInt8](repeating: 0, count: 32)
        rawRepresentation.withUnsafeBytes { sk in
            crypto_x25519_public_key(&pub, sk.bindMemory(to: UInt8.self).baseAddress)
        }
        // 32 octets garantis : ne peut pas échouer.
        return try! X25519PublicKey(rawRepresentation: Data(pub))
    }

    /// DH(self, other). Refuse un secret nul (point d'ordre faible),
    /// comme CryptoKit.
    func sharedSecretFromKeyAgreement(with other: X25519PublicKey) throws -> Data {
        var shared = [UInt8](repeating: 0, count: 32)
        rawRepresentation.withUnsafeBytes { sk in
            other.rawRepresentation.withUnsafeBytes { pk in
                crypto_x25519(&shared,
                              sk.bindMemory(to: UInt8.self).baseAddress,
                              pk.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        defer { crypto_wipe(&shared, 32) }
        var acc: UInt8 = 0
        for b in shared { acc |= b }
        guard acc != 0 else { throw NoiseCryptoError.weakSharedSecret }
        return Data(shared)
    }
}

// MARK: - ChaCha20-Poly1305 (IETF, RFC 8439)

enum ChaChaPolyIETF {
    static let tagSize = 16

    /// Chiffre `plaintext`. Renvoie (chiffré, tag de 16 octets).
    static func seal(_ plaintext: Data, key: Data, nonce: Data, authenticating ad: Data) throws -> (ciphertext: Data, tag: Data) {
        guard key.count == 32 else { throw NoiseCryptoError.invalidKeyLength }
        guard nonce.count == 12 else { throw NoiseCryptoError.invalidNonceLength }
        var ctx = crypto_aead_ctx()
        var out = [UInt8](repeating: 0, count: plaintext.count)
        var mac = [UInt8](repeating: 0, count: tagSize)
        key.withUnsafeBytes { k in
            nonce.withUnsafeBytes { n in
                crypto_aead_init_ietf(&ctx, k.bindMemory(to: UInt8.self).baseAddress,
                                      n.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        // Un contexte neuf par message : le premier message d'un flux Monocypher
        // est exactement l'AEAD RFC 8439 (le flux se recle ensuite, on ne s'en sert pas).
        ad.withUnsafeBytes { a in
            plaintext.withUnsafeBytes { p in
                crypto_aead_write(&ctx, &out, &mac,
                                  a.bindMemory(to: UInt8.self).baseAddress, ad.count,
                                  p.bindMemory(to: UInt8.self).baseAddress, plaintext.count)
            }
        }
        crypto_wipe(&ctx, MemoryLayout<crypto_aead_ctx>.size)
        return (Data(out), Data(mac))
    }

    /// Déchiffre et vérifie le tag. Lève `authenticationFailure` si altéré.
    static func open(ciphertext: Data, tag: Data, key: Data, nonce: Data, authenticating ad: Data) throws -> Data {
        guard key.count == 32 else { throw NoiseCryptoError.invalidKeyLength }
        guard nonce.count == 12 else { throw NoiseCryptoError.invalidNonceLength }
        guard tag.count == tagSize else { throw NoiseCryptoError.authenticationFailure }
        var ctx = crypto_aead_ctx()
        var out = [UInt8](repeating: 0, count: ciphertext.count)
        key.withUnsafeBytes { k in
            nonce.withUnsafeBytes { n in
                crypto_aead_init_ietf(&ctx, k.bindMemory(to: UInt8.self).baseAddress,
                                      n.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        let status: Int32 = tag.withUnsafeBytes { t in
            ad.withUnsafeBytes { a in
                ciphertext.withUnsafeBytes { c in
                    crypto_aead_read(&ctx, &out,
                                     t.bindMemory(to: UInt8.self).baseAddress,
                                     a.bindMemory(to: UInt8.self).baseAddress, ad.count,
                                     c.bindMemory(to: UInt8.self).baseAddress, ciphertext.count)
                }
            }
        }
        crypto_wipe(&ctx, MemoryLayout<crypto_aead_ctx>.size)
        guard status == 0 else {
            crypto_wipe(&out, out.count)
            throw NoiseCryptoError.authenticationFailure
        }
        return Data(out)
    }
}
