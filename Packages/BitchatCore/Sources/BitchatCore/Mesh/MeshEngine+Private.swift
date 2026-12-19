//
// MeshEngine+Private.swift
// BitchatCore (RetroBitchat)
//
// Messages privés chiffrés de bout en bout (Noise XX), compatibles bitchat :
//   - poignée de main : paquets 0x10 dirigés, non signés ;
//   - transport : paquets 0x11 dirigés, non signés, contenu = NoisePayload ;
//   - accusé « délivré » renvoyé automatiquement à la réception.
// Les relais intermédiaires ne voient que du chiffré.
//

import Foundation

extension MeshEngine {

    static let handshakeRetryDelay: TimeInterval = 4


    /// Longueur maximale d'un message privé sur le mesh (TLV 1 octet, comme bitchat).
    public static let maxPrivateMessageBytes = PrivateMessagePacket.maxContentUTF8Bytes

    /// Envoie un message privé. Ouvre la session Noise au besoin ; le message
    /// part dès qu'elle est établie.
    @discardableResult
    public func sendPrivateMessage(_ text: String, to peerID: PeerID, now: Date = Date()) -> MeshPrivateMessage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = UUID().uuidString
        guard !trimmed.isEmpty, peerID != identity.peerID,
              let body = PrivateMessagePacket(messageID: id, content: trimmed).encode() else { return nil }
        let payload = NoisePayload(type: .privateMessage, data: body).encode()
        let state = deliverPrivatePayload(payload, messageID: id, to: peerID, now: now)
        return MeshPrivateMessage(id: id, peerID: peerID, peerNickname: nickname(for: peerID),
                                  text: trimmed, timestamp: now, isOwn: true, state: state)
    }

    /// Accusé de lecture pour un message reçu.
    public func sendReadReceipt(for messageID: String, to peerID: PeerID, now: Date = Date()) {
        let payload = NoisePayload(type: .readReceipt, data: Data(messageID.utf8)).encode()
        _ = deliverPrivatePayload(payload, messageID: nil, to: peerID, now: now)
    }

    public func hasEstablishedSession(with peerID: PeerID) -> Bool {
        sessions[peerID.id]?.isEstablished ?? false
    }

    /// Envoie maintenant si la session est prête, sinon met en file et lance la poignée de main.
    func deliverPrivatePayload(_ payload: Data, messageID: String?, to peerID: PeerID, now: Date) -> MeshDeliveryState {
        let key = peerID.id
        if let session = sessions[key], session.isStale(now: now) {
            sessions[key] = nil
        }
        if let session = sessions[key], session.isEstablished {
            return sendEncrypted(payload, with: session, to: peerID, now: now) ? .sent : .failed
        }
        var queue = pendingPrivate[key] ?? []
        if queue.count < 50 { queue.append((messageID ?? "", payload)) }
        pendingPrivate[key] = queue
        if sessions[key] == nil { startHandshake(with: peerID, now: now) }
        return .sending
    }

    private func sendEncrypted(_ payload: Data, with session: NoisePeerSession, to peerID: PeerID, now: Date) -> Bool {
        guard let ciphertext = try? session.encrypt(payload) else { return false }
        let isFile = payload.first == NoisePayloadType.privateFile.rawValue
        if isFile {
            MeshDiagnostics.shared.log("→ fichier privé chiffré vers \(peerID.id.prefix(8)) (\(ciphertext.count) o, v2)")
        }
        sendDirected(type: .noiseEncrypted, payload: ciphertext, to: peerID, now: now, isPrivateFilePayload: isFile)
        return true
    }

    private func sendDirected(type: MessageType, payload: Data, to peerID: PeerID, now: Date,
                              isPrivateFilePayload: Bool = false) {
        let packet = BitchatPacket(
            type: type.rawValue,
            senderID: identity.peerIDData,
            recipientID: Data(hexString: peerID.id),
            timestamp: UInt64(now.timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: RelayPolicy.maxTTL,
            // Comme bitchat : fichiers privés toujours en v2, le reste en v1 (sauf > 60 Ko).
            version: (payload.count > 60_000 || isPrivateFilePayload) ? 2 : 1)
        markSeen(Self.messageID(for: packet), now: now)
        delegate?.meshEngine(self, broadcast: packet, excluding: nil, delayMs: 0)
    }

    private func startHandshake(with peerID: PeerID, now: Date) {
        guard let (session, message1) = try? NoisePeerSession.initiate(localStatic: identity.noiseKey, now: now) else { return }
        sessions[peerID.id] = session
        MeshDiagnostics.shared.log("→ handshake vers \(peerID.id.prefix(8))")
        sendDirected(type: .noiseHandshake, payload: message1, to: peerID, now: now)
    }

    /// Le pair est à portée (il vient de s'annoncer) et des messages l'attendent :
    /// si aucune session n'avance depuis quelques secondes, on relance la poignée
    /// de main, sans attendre l'expiration de 20 s (le premier message a pu se
    /// perdre sur un lien qui s'est refermé).
    func resumeHandshakeIfWaiting(for peerID: PeerID, now: Date) {
        let key = peerID.id
        guard let queued = pendingPrivate[key], !queued.isEmpty else { return }
        if let session = sessions[key] {
            if session.isEstablished { return }
            guard now.timeIntervalSince(session.startedAt) > Self.handshakeRetryDelay else { return }
        }
        MeshDiagnostics.shared.log("↻ poignée de main relancée vers \(key.prefix(8)) (\(queued.count) en attente)")
        startHandshake(with: peerID, now: now)
    }

    /// Relance les poignées de main bloquées (à appeler périodiquement).
    public func retryStalledHandshakes(now: Date = Date()) {
        for (key, session) in sessions where session.isStale(now: now) {
            sessions[key] = nil
            guard let queued = pendingPrivate[key], !queued.isEmpty else { continue }
            let peerID = PeerID(str: key)
            if knownPeers.contains(where: { $0.peerID == peerID }) {
                startHandshake(with: peerID, now: now)
            } else {
                // Hors de portée : on confie les messages au courrier.
                pendingPrivate[key] = nil
                for item in queued where !item.id.isEmpty {
                    let carriers = depositCourierMail(typedPayload: item.payload, to: peerID, now: now)
                    delegate?.meshEngine(self, didProduce: .deliveryUpdate(
                        messageID: item.id, peerID: peerID, state: carriers > 0 ? .carried : .failed))
                }
            }
        }
    }

    // MARK: - Réception

    func handleHandshake(_ packet: BitchatPacket, now: Date) {
        let sender = PeerID(hexData: packet.senderID)
        let key = sender.id
        let message = packet.payload
        let isInitiation = message.count == 32  // message 1 de XX : clé éphémère seule

        if isInitiation, let existing = sessions[key], existing.isEstablished {
            MeshDiagnostics.shared.log("⚠ \(key.prefix(8)) relance le chiffrement alors que la session était établie (il a rejeté un de nos paquets ?)")
        }
        do {
            if isInitiation {
                if let existing = sessions[key], existing.isInitiatorHandshake,
                   !existing.isStale(now: now), identity.peerID.id < key {
                    // Les deux ont lancé en même temps : le plus petit identifiant garde l'initiative.
                    return
                }
                let (session, message2) = try NoisePeerSession.respond(
                    to: message, localStatic: identity.noiseKey, now: now)
                sessions[key] = session
                sendDirected(type: .noiseHandshake, payload: message2, to: sender, now: now)
                return
            }

            guard let session = sessions[key], !session.isEstablished else { return }
            let reply = try session.continueHandshake(with: message)
            if let reply = reply {
                sendDirected(type: .noiseHandshake, payload: reply, to: sender, now: now)
            }
            if session.isEstablished { sessionDidEstablish(session, with: sender, now: now) }
        } catch {
            sessions[key] = nil
        }
    }

    private func sessionDidEstablish(_ session: NoisePeerSession, with peerID: PeerID, now: Date) {
        // La clé authentifiée par Noise doit correspondre à l'identifiant du pair.
        guard let remote = session.remoteStaticKey, PeerID(publicKey: remote).id == peerID.id else {
            sessions[peerID.id] = nil
            return
        }
        delegate?.meshEngine(self, didProduce: .sessionEstablished(peerID))
        sendAuthenticatedPeerState(with: session, to: peerID, now: now)
        let queued = pendingPrivate.removeValue(forKey: peerID.id) ?? []
        for item in queued {
            let ok = sendEncrypted(item.payload, with: session, to: peerID, now: now)
            if !item.id.isEmpty {
                delegate?.meshEngine(self, didProduce: .deliveryUpdate(
                    messageID: item.id, peerID: peerID, state: ok ? .sent : .failed))
            }
        }
    }

    func handleEncrypted(_ packet: BitchatPacket, now: Date) {
        let sender = PeerID(hexData: packet.senderID)
        guard let session = sessions[sender.id], session.isEstablished else { return }
        guard let plaintext = try? session.decrypt(packet.payload),
              let payload = NoisePayload.decode(plaintext) else { return }

        switch payload.type {
        case .privateMessage?:
            guard let body = PrivateMessagePacket.decode(from: payload.data) else { return }
            let message = MeshPrivateMessage(
                id: body.messageID, peerID: sender, peerNickname: nickname(for: sender),
                text: body.content,
                timestamp: Date(timeIntervalSince1970: TimeInterval(packet.timestamp) / 1000),
                isOwn: false, state: .delivered)
            delegate?.meshEngine(self, didProduce: .privateMessage(message))
            let ack = NoisePayload(type: .delivered, data: Data(body.messageID.utf8)).encode()
            _ = sendEncrypted(ack, with: session, to: sender, now: now)
        case .delivered?:
            if let id = String(data: payload.data, encoding: .utf8) {
                delegate?.meshEngine(self, didProduce: .deliveryUpdate(messageID: id, peerID: sender, state: .delivered))
            }
        case .readReceipt?:
            if let id = String(data: payload.data, encoding: .utf8) {
                delegate?.meshEngine(self, didProduce: .deliveryUpdate(messageID: id, peerID: sender, state: .read))
            }
        case .privateFile?:
            handlePrivateFile(payload.data, from: sender, timestamp: packet.timestamp)
        case .authenticatedPeerState?:
            handleAuthenticatedPeerState(payload.data, session: session, from: sender, now: now)
        default:
            break
        }
    }

    // MARK: - État authentifié (preuve de capacité des médias privés)

    /// Envoie nos capacités et notre clé de signature à l'intérieur de la session.
    private func sendAuthenticatedPeerState(with session: NoisePeerSession, to peerID: PeerID, now: Date) {
        let state = AuthenticatedPeerStatePacket(capabilities: Self.localCapabilities,
                                                 signingPublicKey: identity.signingPublicKey)
        guard let body = state.encode() else { return }
        let payload = NoisePayload(type: .authenticatedPeerState, data: body).encode()
        _ = sendEncrypted(payload, with: session, to: peerID, now: now)
        MeshDiagnostics.shared.log("→ état authentifié (médias privés chiffrés) vers \(peerID.id.prefix(8))")
    }

    private func handleAuthenticatedPeerState(_ data: Data, session: NoisePeerSession, from sender: PeerID, now: Date) {
        guard let state = AuthenticatedPeerStatePacket.decode(from: data),
              let remote = session.remoteStaticKey, PeerID(publicKey: remote).id == sender.id else {
            MeshDiagnostics.shared.log("  ✗ état authentifié illisible de \(sender.id.prefix(8))")
            return
        }
        // La clé de signature annoncée doit être celle prouvée dans la session.
        if let peer = knownPeers.first(where: { $0.peerID == sender }), peer.signingPublicKey != state.signingPublicKey {
            MeshDiagnostics.shared.log("  ✗ état authentifié : clé de signature différente de l'annonce")
            return
        }
        session.peerStateVerified = true
        MeshDiagnostics.shared.log("← état authentifié de \(sender.id.prefix(8)) (médias chiffrés : \(state.capabilities.contains(.privateMedia) ? "oui" : "non"))")
        // Réponse en écho (bornée : l'officiel n'en renvoie qu'une par session).
        guard session.peerStateReplies < 2 else { return }
        session.peerStateReplies += 1
        sendAuthenticatedPeerState(with: session, to: sender, now: now)
    }

    func nickname(for peerID: PeerID) -> String {
        knownPeers.first { $0.peerID == peerID }?.nickname ?? String(peerID.id.prefix(8))
    }
}
