//
// MeshEngine+Courier.swift
// BitchatCore (RetroBitchat)
//
// Courrier « porté à la main » (COURIER_ENVELOPE 0x04), compatible bitchat :
// quand le destinataire d'un message privé est hors de portée, le message est
// scellé pour lui seul (Noise X, sur sa clé statique) et confié aux voisins.
// Ceux-ci le transportent physiquement et le remettent quand ils croisent le
// destinataire. Le porteur ne voit ni le contenu ni l'expéditeur, seulement
// une étiquette qui change chaque jour.
//
// Rôles gérés : destinataire (ouvrir), porteur (stocker, remettre),
// expéditeur (sceller, déposer). Les enveloppes « v2 » (prékeys) sont portées
// mais ne peuvent pas nous être adressées : on ne publie pas de prékeys.
//

import Foundation

struct CourierMailbox {
    struct Item {
        let envelope: CourierEnvelope
        let depositorKey: Data
        let receivedAt: Date
    }

    static let capacity = 200
    static let perDepositor = 20

    private(set) var items: [Item] = []

    mutating func deposit(_ envelope: CourierEnvelope, from depositorKey: Data, now: Date) -> Bool {
        purge(now: now)
        guard !items.contains(where: { $0.envelope.ciphertext == envelope.ciphertext }),
              items.filter({ $0.depositorKey == depositorKey }).count < Self.perDepositor else { return false }
        if items.count >= Self.capacity { items.removeFirst() }
        items.append(Item(envelope: envelope, depositorKey: depositorKey, receivedAt: now))
        return true
    }

    /// Retire et renvoie les enveloppes destinées à cette clé statique.
    mutating func take(for noiseKey: Data, now: Date) -> [CourierEnvelope] {
        purge(now: now)
        let tags = Set(CourierEnvelope.candidateTags(noiseStaticKey: noiseKey, around: now))
        let matching = items.filter { tags.contains($0.envelope.recipientTag) }
        items.removeAll { tags.contains($0.envelope.recipientTag) }
        return matching.map(\.envelope)
    }

    private mutating func purge(now: Date) {
        items.removeAll { $0.envelope.isExpired(at: now) }
    }
}

extension MeshEngine {

    static let courierPrologue = Data("bitchat-courier-v1".utf8)
    static let courierCopies: UInt8 = 2
    static let maxCouriersPerMessage = 3

    public var carriedMailCount: Int { courierMailbox.items.count }

    // MARK: - Expéditeur

    /// Scelle un message privé pour un pair hors de portée et le confie aux
    /// voisins actuels. Renvoie le nombre de porteurs sollicités.
    @discardableResult
    func depositCourierMail(typedPayload: Data, to recipient: PeerID, now: Date) -> Int {
        guard let recipientKey = noiseKeyDirectory[recipient.id],
              let remote = try? NoiseHandshakeState.validatePublicKey(recipientKey) else { return 0 }
        let hs = NoiseHandshakeState(role: .initiator, pattern: .X, keychain: EphemeralKeychain(),
                                     localStaticKey: identity.noiseKey, remoteStaticKey: remote,
                                     prologue: Self.courierPrologue)
        guard let sealed = try? hs.writeMessage(payload: typedPayload) else { return 0 }
        let envelope = CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(noiseStaticKey: recipientKey,
                                                       epochDay: CourierEnvelope.epochDay(for: now)),
            expiry: UInt64((now.timeIntervalSince1970 + CourierEnvelope.maxLifetimeSeconds) * 1000),
            ciphertext: sealed,
            copies: Self.courierCopies)
        guard let payload = envelope.encode() else { return 0 }
        let couriers = knownPeers
            .filter { $0.peerID != recipient }
            .sorted { $0.lastSeen > $1.lastSeen }
            .prefix(Self.maxCouriersPerMessage)
        for courier in couriers {
            sendCourierPacket(payload, to: courier.peerID, now: now)
        }
        return couriers.count
    }

    private func sendCourierPacket(_ payload: Data, to peerID: PeerID, now: Date) {
        let base = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: identity.peerIDData,
            recipientID: Data(hexString: peerID.id),
            timestamp: UInt64(now.timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: RelayPolicy.maxTTL)
        // Signé : le porteur authentifie le déposant avant d'accepter.
        guard let signed = identity.sign(base) else { return }
        markSeen(Self.messageID(for: signed), now: now)
        delegate?.meshEngine(self, broadcast: signed, excluding: nil, delayMs: 0)
    }

    // MARK: - Réception (destinataire ou porteur)

    func handleCourier(_ packet: BitchatPacket, now: Date) {
        guard let envelope = CourierEnvelope.decode(packet.payload), !envelope.isExpired(at: now) else { return }
        let myTags = CourierEnvelope.candidateTags(noiseStaticKey: identity.noisePublicKey, around: now)
        if myTags.contains(envelope.recipientTag), envelope.prekeyID == nil, openCourier(envelope, now: now) {
            return
        }
        // Dépôt pour quelqu'un d'autre : seulement d'un pair connu, signature vérifiée.
        let depositor = PeerID(hexData: packet.senderID)
        guard let peer = knownPeers.first(where: { $0.peerID == depositor }),
              verify(packet, signingKey: peer.signingPublicKey) else { return }
        _ = courierMailbox.deposit(envelope.withCopies(min(envelope.copies, CourierEnvelope.maxCopies)),
                                   from: peer.noisePublicKey, now: now)
    }

    private func openCourier(_ envelope: CourierEnvelope, now: Date) -> Bool {
        let hs = NoiseHandshakeState(role: .responder, pattern: .X, keychain: EphemeralKeychain(),
                                     localStaticKey: identity.noiseKey, prologue: Self.courierPrologue)
        guard let typed = try? hs.readMessage(envelope.ciphertext),
              let senderKey = hs.getRemoteStaticPublicKey()?.rawRepresentation else { return false }
        guard let payload = NoisePayload.decode(typed), payload.type == .privateMessage,
              let body = PrivateMessagePacket.decode(from: payload.data),
              openedCourierIDs.insert(body.messageID).inserted else { return true }
        let sender = PeerID(publicKey: senderKey)
        noiseKeyDirectory[sender.id] = senderKey
        let message = MeshPrivateMessage(id: body.messageID, peerID: sender,
                                         peerNickname: nickname(for: sender), text: body.content,
                                         timestamp: now, isOwn: false, state: .delivered)
        delegate?.meshEngine(self, didProduce: .privateMessage(message))
        return true
    }

    // MARK: - Porteur : remise

    /// Remet le courrier transporté à un pair qui vient de s'annoncer.
    func handOverCourierMail(to peer: MeshPeer, now: Date) {
        let envelopes = courierMailbox.take(for: peer.noisePublicKey, now: now)
        for envelope in envelopes {
            guard let payload = envelope.withCopies(1).encode() else { continue }
            sendCourierPacket(payload, to: peer.peerID, now: now)
        }
    }
}
