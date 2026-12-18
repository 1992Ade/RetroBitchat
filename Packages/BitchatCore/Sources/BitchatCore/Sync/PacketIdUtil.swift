//
// PacketIdUtil.swift
// BitchatCore (RetroBitchat)
//
// Identifiant de paquet pour la synchronisation, identique à bitchat :
// 16 premiers octets de SHA-256(type | senderID | timestamp big-endian | payload).
//

import Foundation

enum PacketIdUtil {
    static func computeId(_ packet: BitchatPacket) -> Data {
        var input = Data(capacity: 1 + packet.senderID.count + 8 + packet.payload.count)
        input.append(packet.type)
        input.append(packet.senderID)
        var tsBE = packet.timestamp.bigEndian
        withUnsafeBytes(of: &tsBE) { input.append(contentsOf: $0) }
        input.append(packet.payload)
        return Data(input.sha256Hash().prefix(16))
    }
}
