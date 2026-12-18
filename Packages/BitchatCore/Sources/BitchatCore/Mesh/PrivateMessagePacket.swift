//
// PrivateMessagePacket.swift
// BitchatCore (RetroBitchat)
//
// Porté depuis bitchat (Protocols/Packets.swift, domaine public) :
// contenu TLV d'un message privé, à l'intérieur du chiffrement Noise.
//

import Foundation

struct PrivateMessagePacket {
    /// Legacy 1-byte content TLV limit (`TLVType.content = 0x01`). Enforced on
    /// BLE mesh and standard text DMs for full backward compatibility with older
    /// BitChat iOS and Android decoders that reject unknown TLV tags.
    static let maxContentUTF8Bytes = 255

    /// Maximum UTF-8 byte length supported by `TLVType.extendedContent` (`0x02`),
    /// used on decode and for Nostr (`bitchat1:`) encrypted remote media markers
    /// (`[bitchat-media:v1:...]`). Sized to fit inside
    /// `CourierEnvelope.maxCiphertextBytes` and
    /// `NotificationServiceProcessor.maxPlaintextBytes`.
    static let maxExtendedContentUTF8Bytes = 16_000

    /// Returns `true` when `content` fits inside the legacy 1-byte `0x01` TLV
    /// supported by every BitChat iOS and Android client (including BLE mesh).
    static func contentFitsOnWire(_ content: String) -> Bool {
        content.utf8.count <= maxContentUTF8Bytes
    }

    /// Returns `true` when `content` is a standalone `[bitchat-media:v1:...]`
    /// encrypted remote media marker eligible for `0x02` encoding over Nostr
    /// (`bitchat1:`). Plain text DMs stay on legacy `0x01` (255 bytes) so older
    /// clients never silently drop long text messages.
    static func allowsExtendedEncodingOverNostr(_ content: String) -> Bool {
        EncryptedRemoteMedia.parseMarker(from: content) != nil
    }

    /// Returns `true` when `content` can be encoded for Nostr (`bitchat1:`):
    /// either within the legacy 255-byte `0x01` limit or as a valid encrypted
    /// remote media marker within `maxExtendedContentUTF8Bytes`.
    static func contentFitsOnNostrWire(_ content: String) -> Bool {
        let byteCount = content.utf8.count
        if byteCount <= maxContentUTF8Bytes {
            return true
        }
        return allowsExtendedEncodingOverNostr(content)
            && byteCount <= maxExtendedContentUTF8Bytes
    }

    let messageID: String
    let content: String

    private enum TLVType: UInt8 {
        case messageID = 0x00
        case content = 0x01
        case extendedContent = 0x02
    }

    func encode(allowExtendedContent: Bool = false) -> Data? {
        let contentLimit = allowExtendedContent ? Self.maxExtendedContentUTF8Bytes : Self.maxContentUTF8Bytes
        guard let messageIDData = messageID.data(using: .utf8),
              messageIDData.count <= Self.maxContentUTF8Bytes,
              let contentData = content.data(using: .utf8),
              contentData.count <= contentLimit else {
            return nil
        }
        let usesExtendedContent = contentData.count > Self.maxContentUTF8Bytes
        let contentHeaderBytes = usesExtendedContent ? 3 : 2
        var data = Data()
        data.reserveCapacity(2 + messageIDData.count + contentHeaderBytes + contentData.count)
        data.append(TLVType.messageID.rawValue)
        data.append(UInt8(messageIDData.count))
        data.append(messageIDData)
        if usesExtendedContent {
            data.append(TLVType.extendedContent.rawValue)
            data.appendBigEndian(UInt16(contentData.count))
        } else {
            data.append(TLVType.content.rawValue)
            data.append(UInt8(contentData.count))
        }
        data.append(contentData)
        return data
    }

    static func decode(from data: Data) -> PrivateMessagePacket? {
        var cursor = data.startIndex
        var messageID: String?
        var content: String?

        while cursor < data.endIndex {
            let remaining = data.distance(from: cursor, to: data.endIndex)
            // Preserve legacy behavior: a lone trailing byte after the last TLV
            // is shorter than a TLV header and terminates iteration cleanly.
            guard remaining >= 2 else { break }

            let typeRaw = data[cursor]
            cursor = data.index(after: cursor)
            guard let type = TLVType(rawValue: typeRaw) else { return nil }

            let length: Int
            switch type {
            case .messageID, .content:
                length = Int(data[cursor])
                cursor = data.index(after: cursor)
            case .extendedContent:
                guard data.distance(from: cursor, to: data.endIndex) >= 2 else { return nil }
                let hi = Int(data[cursor])
                let lo = Int(data[data.index(after: cursor)])
                length = (hi << 8) | lo
                cursor = data.index(cursor, offsetBy: 2)
                guard length <= Self.maxExtendedContentUTF8Bytes else { return nil }
            }

            guard data.distance(from: cursor, to: data.endIndex) >= length else { return nil }
            let valueEnd = data.index(cursor, offsetBy: length)
            let value = data[cursor..<valueEnd]
            cursor = valueEnd

            switch type {
            case .messageID:
                guard messageID == nil,
                      let decoded = String(data: value, encoding: .utf8) else { return nil }
                messageID = decoded
            case .content, .extendedContent:
                guard content == nil,
                      let decoded = String(data: value, encoding: .utf8) else { return nil }
                content = decoded
            }
        }

        guard let messageID, let content else { return nil }
        return PrivateMessagePacket(messageID: messageID, content: content)
    }
}
