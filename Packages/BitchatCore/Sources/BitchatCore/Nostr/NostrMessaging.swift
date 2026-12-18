//
// NostrMessaging.swift
// BitchatCore (RetroBitchat)
//
// Ce que RetroBitchat échange sur Nostr, au format de bitchat :
//   - canaux géolocalisés : événements éphémères kind 20000, tags g (geohash)
//     et n (pseudo) ;
//   - messages privés dans ces canaux : NIP-17 (rumeur 14 → sceau 13 →
//     emballage 1059) avec, à l'intérieur, un paquet bitchat « bitchat1: ».
// Indépendant du réseau : la connexion aux relais est dans l'app.
//

import Foundation

// MARK: - Clés

public struct NostrKeyPair {
    let key: BitSecp256k1.SchnorrPrivateKey

    public var privateKey: Data { key.dataRepresentation }
    public var publicKeyHex: String { key.xonlyPublicKey.hexEncodedString() }

    public init() throws { key = try BitSecp256k1.SchnorrPrivateKey() }
    public init(privateKey: Data) throws { key = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: privateKey) }

    /// Identité propre à un geohash, dérivée d'une graine locale : on n'est pas
    /// reliable d'un canal à l'autre.
    public static func forGeohash(_ geohash: String, seed: Data) throws -> NostrKeyPair {
        var material = Data("retrobitchat-geohash:\(geohash.lowercased())".utf8)
        for _ in 0..<8 {
            let candidate = CCHMAC.authenticationCode(for: material, using: CCKey(data: seed))
            if let pair = try? NostrKeyPair(privateKey: candidate) { return pair }
            material = candidate
        }
        throw NostrError.cryptographicFailure
    }
}

// MARK: - Canaux géolocalisés

public struct GeohashMessage: Equatable {
    public let id: String
    public let geohash: String
    public let pubkey: String
    public let nickname: String
    public let content: String
    public let date: Date
    public let isOwn: Bool

    /// Comme bitchat : « pseudo#abcd » (4 derniers caractères de la clé).
    public var displayName: String { "\(nickname)#\(pubkey.suffix(4))" }
}

public enum GeohashChannel {

    public static func makeMessage(_ content: String, geohash: String, nickname: String,
                                   key: NostrKeyPair, now: Date = Date()) throws -> NostrEvent {
        var tags = [["g", geohash.lowercased()]]
        let nick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nick.isEmpty { tags.append(["n", nick]) }
        return try NostrEvent(pubkey: key.publicKeyHex, createdAt: now, kind: .ephemeralEvent,
                              tags: tags, content: content).sign(with: key.key)
    }

    public static func makePresence(geohash: String, key: NostrKeyPair, now: Date = Date()) throws -> NostrEvent {
        try NostrEvent(pubkey: key.publicKeyHex, createdAt: now, kind: .geohashPresence,
                       tags: [["g", geohash.lowercased()]], content: "").sign(with: key.key)
    }

    /// Filtre d'abonnement (REQ) pour un canal.
    public static func filter(geohash: String, since: Date) -> [String: Any] {
        ["kinds": [NostrKind.ephemeralEvent.rawValue], "#g": [geohash.lowercased()],
         "since": Int(since.timeIntervalSince1970), "limit": 200]
    }

    /// Valide et décode un événement reçu d'un relais.
    public static func parse(_ event: NostrEvent, ownPubkey: String?) -> GeohashMessage? {
        guard event.kind == NostrKind.ephemeralEvent.rawValue,
              let geohash = event.tags.first(where: { $0.count >= 2 && $0[0] == "g" })?[1],
              !event.content.isEmpty, event.isValidSignature() else { return nil }
        let nick = event.tags.first(where: { $0.count >= 2 && $0[0] == "n" })?[1] ?? "anon"
        return GeohashMessage(id: event.id, geohash: geohash, pubkey: event.pubkey,
                              nickname: MeshEngine.sanitizedNickname(nick, fallback: "anon"),
                              content: event.content,
                              date: Date(timeIntervalSince1970: TimeInterval(event.created_at)),
                              isOwn: event.pubkey == ownPubkey)
    }
}

// MARK: - Messages privés NIP-17

public struct NostrPrivateMessage: Equatable {
    public let messageID: String
    public let senderPubkey: String
    public let content: String
    public let date: Date
}

public enum NostrDirectMessages {

    /// Construit l'emballage 1059 prêt à publier.
    public static func wrap(content: String, messageID: String, to recipientPubkey: String,
                            from sender: NostrKeyPair, now: Date = Date()) throws -> NostrEvent {
        guard let recipient = Data(hexString: recipientPubkey), recipient.count == 32,
              let embedded = embedPrivateMessage(content, messageID: messageID, now: now) else {
            throw NostrError.invalidPublicKey
        }
        let rumor = try NostrEvent(pubkey: sender.publicKeyHex, createdAt: now, kind: .dm,
                                   tags: [["p", recipientPubkey.lowercased()]], content: embedded)
            .withComputedEventId()
        let sealContent = try BitchatLegacyEnvelope.seal(Data(try rumor.jsonString().utf8),
                                                         senderPrivateKey: sender.privateKey,
                                                         recipientXOnly: recipient)
        let seal = try NostrEvent(pubkey: sender.publicKeyHex, createdAt: randomized(now), kind: .seal,
                                  tags: [], content: sealContent).sign(with: sender.key)
        let wrapKey = try NostrKeyPair()
        let wrapContent = try BitchatLegacyEnvelope.seal(Data(try seal.jsonString().utf8),
                                                         senderPrivateKey: wrapKey.privateKey,
                                                         recipientXOnly: recipient)
        return try NostrEvent(pubkey: wrapKey.publicKeyHex, createdAt: randomized(now), kind: .giftWrap,
                              tags: [["p", recipientPubkey.lowercased()]], content: wrapContent)
            .sign(with: wrapKey.key)
    }

    /// Ouvre un emballage reçu (enveloppe « v2: » ou NIP-44).
    public static func unwrap(_ giftWrap: NostrEvent, with recipient: NostrKeyPair) -> NostrPrivateMessage? {
        guard giftWrap.kind == NostrKind.giftWrap.rawValue, giftWrap.isValidSignature(),
              let sealJSON = decryptLayer(giftWrap.content, from: giftWrap.pubkey, with: recipient),
              let seal = parseEvent(sealJSON), seal.kind == NostrKind.seal.rawValue, seal.isValidSignature(),
              let rumorJSON = decryptLayer(seal.content, from: seal.pubkey, with: recipient),
              let rumor = parseEvent(rumorJSON), rumor.kind == NostrKind.dm.rawValue,
              rumor.pubkey == seal.pubkey,
              let (messageID, text) = extractPrivateMessage(rumor.content) else { return nil }
        return NostrPrivateMessage(messageID: messageID, senderPubkey: seal.pubkey, content: text,
                                   date: Date(timeIntervalSince1970: TimeInterval(rumor.created_at)))
    }

    public static func filter(for pubkey: String, since: Date) -> [String: Any] {
        ["kinds": [NostrKind.giftWrap.rawValue], "#p": [pubkey], "since": Int(since.timeIntervalSince1970)]
    }

    // MARK: Interne

    private static func decryptLayer(_ content: String, from senderPubkey: String, with me: NostrKeyPair) -> String? {
        guard let sender = Data(hexString: senderPubkey), sender.count == 32 else { return nil }
        if content.hasPrefix("v2:") {
            guard let pt = try? BitchatLegacyEnvelope.open(content, recipientPrivateKey: me.privateKey,
                                                           senderXOnly: sender) else { return nil }
            return String(data: pt, encoding: .utf8)
        }
        guard let ck = try? NIP44v2.conversationKey(privateKey: me.privateKey, peerXOnlyPublicKey: sender) else { return nil }
        return try? NIP44v2.decrypt(payload: content, conversationKey: ck)
    }

    static func parseEvent(_ json: String) -> NostrEvent? {
        guard let data = json.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return try? NostrEvent(from: dict)
    }

    private static func randomized(_ now: Date) -> Date {
        now.addingTimeInterval(-TimeInterval.random(in: 0...(2 * 24 * 3600)))
    }

    /// « bitchat1: » + base64url(paquet bitchat 0x11 contenant NoisePayload(message privé)).
    static func embedPrivateMessage(_ content: String, messageID: String, now: Date) -> String? {
        guard let tlv = PrivateMessagePacket(messageID: messageID, content: content).encode() else { return nil }
        let packet = BitchatPacket(type: MessageType.noiseEncrypted.rawValue,
                                   senderID: CCRandom.bytes(8),  // non reliable, comme bitchat
                                   recipientID: nil,
                                   timestamp: UInt64(now.timeIntervalSince1970 * 1000),
                                   payload: NoisePayload(type: .privateMessage, data: tlv).encode(),
                                   signature: nil, ttl: 7)
        guard let data = packet.toBinaryData() else { return nil }
        return "bitchat1:" + Base64URL.encode(data)
    }

    static func extractPrivateMessage(_ content: String) -> (String, String)? {
        guard content.hasPrefix("bitchat1:"),
              let data = Base64URL.decode(String(content.dropFirst("bitchat1:".count))),
              let packet = BinaryProtocol.decode(data),
              let payload = NoisePayload.decode(packet.payload), payload.type == .privateMessage,
              let pm = PrivateMessagePacket.decode(from: payload.data) else { return nil }
        return (pm.messageID, pm.content)
    }
}
