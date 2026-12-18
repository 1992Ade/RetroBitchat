//
// AnnouncementPacket.swift
// BitchatCore (RetroBitchat)
//
// Porté tel quel depuis bitchat (Protocols/Packets.swift, domaine public) :
// charge utile TLV du paquet announce (0x01).
//

import Foundation

struct AnnouncementPacket {
    let nickname: String
    let noisePublicKey: Data            // Noise static public key (Curve25519.KeyAgreement)
    let signingPublicKey: Data          // Ed25519 public key for signing
    let directNeighbors: [Data]?        // 8-byte peer IDs
    let capabilities: PeerCapabilities? // advertised feature bits; nil when absent (old clients)
    /// Rendezvous geohash cell this peer bridges, when advertising `.bridge`.
    /// Coarse (cell-level) by design; lets mesh-only peers compose correctly
    /// tagged rendezvous events without their own location fix.
    let bridgeGeohash: String?

    init(
        nickname: String,
        noisePublicKey: Data,
        signingPublicKey: Data,
        directNeighbors: [Data]?,
        capabilities: PeerCapabilities? = nil,
        bridgeGeohash: String? = nil
    ) {
        self.nickname = nickname
        self.noisePublicKey = noisePublicKey
        self.signingPublicKey = signingPublicKey
        self.directNeighbors = directNeighbors
        self.capabilities = capabilities
        self.bridgeGeohash = bridgeGeohash
    }

    private enum TLVType: UInt8 {
        case nickname = 0x01
        case noisePublicKey = 0x02
        case signingPublicKey = 0x03
        case directNeighbors = 0x04
        case capabilities = 0x05
        case bridgeGeohash = 0x06
    }

    func encode() -> Data? {
        guard let nicknameData = nickname.data(using: .utf8), nicknameData.count <= 255,
              noisePublicKey.count <= 255,
              signingPublicKey.count <= 255 else { return nil }

        var writer = TLVWriter(
            lengthWidth: .oneByte,
            capacity: 2 + nicknameData.count + 2 + noisePublicKey.count + 2 + signingPublicKey.count
        )
        writer.append(TLVType.nickname.rawValue, nicknameData)
        writer.append(TLVType.noisePublicKey.rawValue, noisePublicKey)
        writer.append(TLVType.signingPublicKey.rawValue, signingPublicKey)

        // TLV for direct neighbors (optional)
        if let neighbors = directNeighbors, !neighbors.isEmpty {
            let prefixNeighbors = neighbors.prefix(10)
            var totalBytes = 0
            for n in prefixNeighbors { totalBytes += n.count }
            if totalBytes > 0 && totalBytes % 8 == 0 {
                var neighborsData = Data()
                neighborsData.reserveCapacity(totalBytes)
                for n in prefixNeighbors { neighborsData.append(n) }
                writer.append(TLVType.directNeighbors.rawValue, neighborsData)
            }
        }

        // TLV for capabilities (optional)
        if let capabilities {
            let capabilityBytes = capabilities.encoded()
            guard capabilityBytes.count <= 255 else { return nil }
            writer.append(TLVType.capabilities.rawValue, capabilityBytes)
        }

        // TLV for bridge rendezvous cell (optional; old clients skip it)
        if let bridgeGeohash,
           let cellData = bridgeGeohash.data(using: .utf8),
           !cellData.isEmpty, cellData.count <= 12 {
            writer.append(TLVType.bridgeGeohash.rawValue, cellData)
        }

        return writer.data
    }

    static func decode(from data: Data) -> AnnouncementPacket? {
        var reader = TLVReader(data, lengthWidth: .oneByte)
        var nickname: String?
        var noisePublicKey: Data?
        var signingPublicKey: Data?
        var directNeighbors: [Data]?
        var capabilities: PeerCapabilities?
        var bridgeGeohash: String?

        loop: while true {
            switch reader.next(allowTrailingHeaderRemainder: true) {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let typeRaw, let value):
                guard let type = TLVType(rawValue: typeRaw) else { continue }
                switch type {
                case .nickname:
                    nickname = String(data: value, encoding: .utf8)
                case .noisePublicKey:
                    noisePublicKey = Data(value)
                case .signingPublicKey:
                    signingPublicKey = Data(value)
                case .directNeighbors:
                    if !value.isEmpty && value.count % 8 == 0 {
                        var neighbors = [Data]()
                        let count = value.count / 8
                        for i in 0..<count {
                            let start = value.startIndex + i * 8
                            neighbors.append(Data(value[start..<(start + 8)]))
                        }
                        directNeighbors = neighbors
                    }
                case .capabilities:
                    capabilities = PeerCapabilities(encoded: Data(value))
                case .bridgeGeohash:
                    if value.count <= 12 {
                        bridgeGeohash = String(data: value, encoding: .utf8)
                    }
                }
            }
        }

        guard let nickname, let noisePublicKey, let signingPublicKey else { return nil }
        return AnnouncementPacket(
            nickname: nickname,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            directNeighbors: directNeighbors,
            capabilities: capabilities,
            bridgeGeohash: bridgeGeohash
        )
    }
}
