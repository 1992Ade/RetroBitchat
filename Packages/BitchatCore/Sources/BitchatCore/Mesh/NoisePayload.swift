//
// NoisePayload.swift
// BitchatCore (RetroBitchat)
//
// Ce qui circule à l'intérieur d'une session Noise : un octet de type puis
// les données. Mêmes valeurs que bitchat ; les types non gérés sont ignorés.
//

import Foundation

enum NoisePayloadType: UInt8 {
    case privateMessage = 0x01
    case readReceipt = 0x02
    case delivered = 0x03
    case privateFile = 0x20
    case authenticatedPeerState = 0x21
}

struct NoisePayload {
    let rawType: UInt8
    let data: Data

    var type: NoisePayloadType? { NoisePayloadType(rawValue: rawType) }

    init(type: NoisePayloadType, data: Data) {
        self.rawType = type.rawValue
        self.data = data
    }

    private init(rawType: UInt8, data: Data) {
        self.rawType = rawType
        self.data = data
    }

    func encode() -> Data {
        var out = Data(capacity: 1 + data.count)
        out.append(rawType)
        out.append(data)
        return out
    }

    static func decode(_ data: Data) -> NoisePayload? {
        guard let first = data.first else { return nil }
        return NoisePayload(rawType: first, data: Data(data.dropFirst()))
    }
}
