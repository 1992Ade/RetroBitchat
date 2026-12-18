//
// Data+SHA256.swift
// BitFoundation
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import struct Foundation.Data
import CommonCrypto

private enum SHA256 {
    static let byteCount = Int(CC_SHA256_DIGEST_LENGTH)
    static func hash(data: Data) -> Data {
        var out = [UInt8](repeating: 0, count: byteCount)
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &out) }
        return Data(out)
    }
}

public extension Data {
    /// Returns the hex representation of SHA256 hash
    func sha256Fingerprint() -> String {
        Self.hexString(from: sha256Digest, byteCount: SHA256.byteCount)
    }

    /// Returns the SHA256 hash wrapped in Data
    func sha256Hash() -> Data {
        Data(sha256Digest)
    }

    func sha256Hex() -> String {
        Self.hexString(from: sha256Digest, byteCount: SHA256.byteCount)
    }

    /// Returns the lowercase hex encoding of the first `byteCount` bytes of SHA256(self)
    /// without allocating an intermediate `Data`.
    func sha256PrefixHex(bytes byteCount: Int) -> String {
        let clamped = Swift.max(0, Swift.min(byteCount, SHA256.byteCount))
        guard clamped > 0 else { return "" }
        return Self.hexString(from: sha256Digest, byteCount: clamped)
    }
}

internal extension Data {
    /// Returns the first `byteCount` raw bytes of SHA256(self) without hex round-tripping.
    func sha256PrefixBytes(_ byteCount: Int) -> Data {
        let clamped = Swift.max(0, Swift.min(byteCount, SHA256.byteCount))
        guard clamped > 0 else { return Data() }
        return sha256Digest.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return Data() }
            return Data(bytes: base, count: clamped)
        }
    }
}

private extension Data {
    var sha256Digest: Data {
        SHA256.hash(data: self)
    }

    static func hexString(from digest: Data, byteCount: Int) -> String {
        digest.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return ""
            }
            return Self.hexEncodeBytes(src, count: byteCount)
        }
    }
}
