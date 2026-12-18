//
// NostrPrimitives.swift
// BitchatCore (RetroBitchat)
//
// Briques Nostr compatibles bitchat, sans CryptoKit :
//   - base64url, geohash ;
//   - enveloppe privée historique de bitchat « v2: » (XChaCha20-Poly1305,
//     clé = HKDF(ECDH secp256k1, info "nip44-v2")), envoyée par défaut ;
//   - NIP-44 v2 (NIP44v2.swift), accepté en réception ;
//   - choix des relais les plus proches d'un geohash (même algorithme que bitchat).
//

import Foundation
import CMonocypher

// MARK: - Base64url

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

// MARK: - Geohash

public enum Geohash {
    static let alphabet = Array("0123456789bcdefghjkmnpqrstuvwxyz")

    public static func encode(latitude: Double, longitude: Double, precision: Int) -> String {
        var latRange = (-90.0, 90.0), lonRange = (-180.0, 180.0)
        var result = ""
        var bit = 0, ch = 0, even = true
        while result.count < precision {
            if even {
                let mid = (lonRange.0 + lonRange.1) / 2
                if longitude >= mid { ch |= (1 << (4 - bit)); lonRange.0 = mid } else { lonRange.1 = mid }
            } else {
                let mid = (latRange.0 + latRange.1) / 2
                if latitude >= mid { ch |= (1 << (4 - bit)); latRange.0 = mid } else { latRange.1 = mid }
            }
            even.toggle()
            if bit < 4 { bit += 1 } else {
                result.append(alphabet[ch])
                bit = 0; ch = 0
            }
        }
        return result
    }

    public static func isValid(_ geohash: String) -> Bool {
        !geohash.isEmpty && geohash.count <= 12 && geohash.lowercased().allSatisfy { alphabet.contains($0) }
    }

    public static func decodeCenter(_ geohash: String) -> (lat: Double, lon: Double) {
        var latRange = (-90.0, 90.0), lonRange = (-180.0, 180.0)
        var even = true
        for c in geohash.lowercased() {
            guard let value = alphabet.firstIndex(of: c) else { break }
            for i in stride(from: 4, through: 0, by: -1) {
                let bitOn = (value >> i) & 1 == 1
                if even {
                    let mid = (lonRange.0 + lonRange.1) / 2
                    if bitOn { lonRange.0 = mid } else { lonRange.1 = mid }
                } else {
                    let mid = (latRange.0 + latRange.1) / 2
                    if bitOn { latRange.0 = mid } else { latRange.1 = mid }
                }
                even.toggle()
            }
        }
        return ((latRange.0 + latRange.1) / 2, (lonRange.0 + lonRange.1) / 2)
    }
}

// MARK: - Relais proches

public struct GeoRelayDirectory {
    struct Entry { let host: String; let ux: Double; let uy: Double; let uz: Double }
    private let entries: [Entry]

    public var isEmpty: Bool { entries.isEmpty }

    /// CSV au format bitchat : `Relay URL,Latitude,Longitude`.
    public init(csv: String) {
        var parsed: [Entry] = []
        var seen = Set<String>()
        for line in csv.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3, let lat = Double(parts[1]), let lon = Double(parts[2]),
                  (-90...90).contains(lat), (-180...180).contains(lon) else { continue }
            var host = parts[0].lowercased()
            for prefix in ["wss://", "https://"] where host.hasPrefix(prefix) { host = String(host.dropFirst(prefix.count)) }
            while host.hasSuffix("/") { host.removeLast() }
            guard !host.isEmpty, !host.contains(" "), seen.insert(host).inserted else { continue }
            let r = Double.pi / 180
            parsed.append(Entry(host: host, ux: cos(lat * r) * cos(lon * r),
                                uy: cos(lat * r) * sin(lon * r), uz: sin(lat * r)))
        }
        entries = parsed
    }

    public func closestRelays(toGeohash geohash: String, count: Int = 5) -> [String] {
        guard Geohash.isValid(geohash) else { return [] }
        let c = Geohash.decodeCenter(geohash)
        return closestRelays(toLat: c.lat, lon: c.lon, count: count)
    }

    /// Même tri que bitchat : 1 − produit scalaire, puis nom d'hôte.
    public func closestRelays(toLat lat: Double, lon: Double, count: Int = 5) -> [String] {
        let r = Double.pi / 180
        let qx = cos(lat * r) * cos(lon * r), qy = cos(lat * r) * sin(lon * r), qz = sin(lat * r)
        let scored = entries.map { (host: $0.host, score: 1.0 - (qx * $0.ux + qy * $0.uy + qz * $0.uz)) }
        return scored.sorted { $0.score < $1.score || ($0.score == $1.score && $0.host < $1.host) }
            .prefix(count).map { "wss://\($0.host)" }
    }
}

// MARK: - Enveloppe privée bitchat « v2: »

enum BitchatLegacyEnvelope {

    /// Clé = HKDF-SHA256(ECDH, sel vide, info "nip44-v2"), comme bitchat.
    static func key(privateKey: Data, compressedPublicKey: Data) throws -> Data {
        let shared = try BitSecp256k1.ecdhCompressed(privateKey: privateKey, compressedPublicKey: compressedPublicKey)
        return CCHKDF.deriveKey(inputKeyMaterial: CCKey(data: shared), info: Data("nip44-v2".utf8),
                                outputByteCount: 32).data
    }

    static func seal(_ plaintext: Data, senderPrivateKey: Data, recipientXOnly: Data) throws -> String {
        let key = try Self.key(privateKey: senderPrivateKey, compressedPublicKey: Data([0x02]) + recipientXOnly)
        let nonce = CCRandom.bytes(24)
        let (ct, tag) = xchachaSeal(plaintext, key: key, nonce24: nonce)
        return "v2:" + Base64URL.encode(nonce + ct + tag)
    }

    /// Essaie les deux parités de la clé x-only de l'expéditeur.
    static func open(_ payload: String, recipientPrivateKey: Data, senderXOnly: Data) throws -> Data {
        guard payload.hasPrefix("v2:"), let data = Base64URL.decode(String(payload.dropFirst(3))),
              data.count > 40, senderXOnly.count == 32 else { throw NostrError.invalidCiphertext }
        let nonce = Data(data.prefix(24))
        let rest = data.dropFirst(24)
        let tag = Data(rest.suffix(16))
        let ct = Data(rest.dropLast(16))
        for parity: UInt8 in [0x02, 0x03] {
            if let key = try? Self.key(privateKey: recipientPrivateKey, compressedPublicKey: Data([parity]) + senderXOnly),
               let pt = xchachaOpen(ct, tag: tag, key: key, nonce24: nonce) {
                return pt
            }
        }
        throw NostrError.invalidCiphertext
    }

    // XChaCha20-Poly1305 (construction libsodium) via Monocypher.
    static func xchachaSeal(_ plaintext: Data, key: Data, nonce24: Data) -> (Data, Data) {
        var ctx = crypto_aead_ctx()
        var out = [UInt8](repeating: 0, count: plaintext.count)
        var mac = [UInt8](repeating: 0, count: 16)
        key.withUnsafeBytes { k in nonce24.withUnsafeBytes { n in
            crypto_aead_init_x(&ctx, k.bindMemory(to: UInt8.self).baseAddress, n.bindMemory(to: UInt8.self).baseAddress)
        } }
        plaintext.withUnsafeBytes { p in
            crypto_aead_write(&ctx, &out, &mac, nil, 0, p.bindMemory(to: UInt8.self).baseAddress, plaintext.count)
        }
        crypto_wipe(&ctx, MemoryLayout<crypto_aead_ctx>.size)
        return (Data(out), Data(mac))
    }

    static func xchachaOpen(_ ciphertext: Data, tag: Data, key: Data, nonce24: Data) -> Data? {
        var ctx = crypto_aead_ctx()
        var out = [UInt8](repeating: 0, count: ciphertext.count)
        key.withUnsafeBytes { k in nonce24.withUnsafeBytes { n in
            crypto_aead_init_x(&ctx, k.bindMemory(to: UInt8.self).baseAddress, n.bindMemory(to: UInt8.self).baseAddress)
        } }
        let status: Int32 = tag.withUnsafeBytes { t in ciphertext.withUnsafeBytes { c in
            crypto_aead_read(&ctx, &out, t.bindMemory(to: UInt8.self).baseAddress, nil, 0,
                             c.bindMemory(to: UInt8.self).baseAddress, ciphertext.count)
        } }
        crypto_wipe(&ctx, MemoryLayout<crypto_aead_ctx>.size)
        return status == 0 ? Data(out) : nil
    }
}
