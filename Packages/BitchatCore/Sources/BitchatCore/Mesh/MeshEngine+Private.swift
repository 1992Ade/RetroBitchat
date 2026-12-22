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

/// Charge privée envoyée, gardée jusqu'à son accusé pour pouvoir la renvoyer
/// dans une nouvelle session.
struct UnackedPrivate {
    let id: String
    let payload: Data
    let firstSent: Date
    /// Session qui l'a chiffrée la dernière fois.
    var session: ObjectIdentifier
    var sends: Int
    var lastSent: Date

    var isFile: Bool { payload.first == NoisePayloadType.privateFile.rawValue }

    /// Silence après lequel un fichier sans accusé est renvoyé : 45 s plus
    /// 1 s par Ko, le temps que le train de fragments passe (lien de 182 o).
    var retryDelay: TimeInterval { 45 + Double(payload.count) / 1000 }
}

extension MeshEngine {

    /// Délais minimaux entre deux poignées de main lancées vers un même pair.
    /// L'officiel compte chaque message de poignée de main reçu (le 1 et le 3)
    /// et en refuse plus de 10 par minute et par pair ; il abandonne lui-même
    /// une tentative au bout de 10 s. 8 s puis doublement : au plus ~4 essais
    /// la première minute, ~1 par minute ensuite.
    static let handshakeRetryDelays: [TimeInterval] = [8, 16, 32, 60]
    /// Après ce silence, le compteur d'essais repart de zéro.
    static let handshakeAttemptMemory: TimeInterval = 300

    /// Renvoi des charges privées non accusées : nombre d'envois et âge maximum.
    static let maxPrivateSends = 3
    static let unackedLifetime: TimeInterval = 600
    static let maxUnackedPerPeer = 20
    static let maxUnackedBytesPerPeer = 3_000_000
    /// Chiffrés arrivés avant la fin de la poignée de main, gardés par pair (comme l'officiel).
    static let maxEarlyCiphertext = 4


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
            guard sendEncrypted(payload, with: session, to: peerID, now: now) else { return .failed }
            if let id = messageID, !id.isEmpty { trackUnacked(id: id, payload: payload, session: session, peer: key, now: now) }
            return .sent
        }
        var queue = pendingPrivate[key] ?? []
        if queue.count < 50 { queue.append((messageID ?? "", payload)) }
        pendingPrivate[key] = queue
        // Sinon une poignée de main est en cours, ou le recul impose d'attendre :
        // la prochaine annonce du pair la relancera (resumeHandshakeIfWaiting).
        if sessions[key] == nil, mayStartHandshake(with: key, now: now) { startHandshake(with: peerID, now: now) }
        return .sending
    }

    // MARK: - Renvoi après changement de session

    func trackUnacked(id: String, payload: Data, session: NoisePeerSession, peer key: String, now: Date) {
        var list = (unackedPrivate[key] ?? []).filter {
            $0.id != id && now.timeIntervalSince($0.firstSent) < Self.unackedLifetime
        }
        list.append(UnackedPrivate(id: id, payload: payload, firstSent: now,
                                   session: ObjectIdentifier(session), sends: 1, lastSent: now))
        while list.count > Self.maxUnackedPerPeer
                || (list.count > 1 && list.reduce(0, { $0 + $1.payload.count }) > Self.maxUnackedBytesPerPeer) {
            list.removeFirst()
        }
        unackedPrivate[key] = list
    }

    /// Retourne l'identifiant du fichier accusé par un UUID inconnu, s'il y en a un.
    @discardableResult
    private func acknowledge(_ id: String, from key: String) -> String? {
        guard var list = unackedPrivate[key] else { return nil }
        var matched: String?
        if list.contains(where: { $0.id == id }) {
            list.removeAll { $0.id == id }
        } else if !id.hasPrefix("media-"), let oldest = list.firstIndex(where: { $0.isFile }) {
            // L'officiel de l'App Store accuse parfois un fichier privé avec un
            // UUID à lui, pas avec l'identifiant stable « media-… ». Nos messages
            // texte ont des UUID connus : un UUID inconnu accuse donc notre plus
            // ancien fichier en attente.
            MeshDiagnostics.shared.log("✓ accusé \(id.prefix(10)) rapporté au fichier \(list[oldest].id.prefix(14))")
            matched = list[oldest].id
            list.remove(at: oldest)
        }
        unackedPrivate[key] = list.isEmpty ? nil : list
        return matched
    }

    /// Fichier privé parti sans accusé : la fin du train a pu se perdre (lien
    /// fermé juste après, vu le 22/12 avec un vocal). L'officiel renvoie lui
    /// aussi le fichier entier après reconnexion ; il ignore les doublons.
    func retryUnackedFiles(now: Date) {
        for (key, var list) in unackedPrivate {
            guard let session = sessions[key], session.isEstablished, !session.isStale(now: now) else { continue }
            let current = ObjectIdentifier(session)
            let peerID = PeerID(str: key)
            var changed = false
            for i in list.indices where list[i].isFile
                && list[i].sends < Self.maxPrivateSends
                && now.timeIntervalSince(list[i].firstSent) < Self.unackedLifetime
                && now.timeIntervalSince(list[i].lastSent) >= list[i].retryDelay {
                guard sendEncrypted(list[i].payload, with: session, to: peerID, now: now) else { continue }
                list[i].session = current
                list[i].sends += 1
                list[i].lastSent = now
                changed = true
                MeshDiagnostics.shared.log("↻ fichier sans accusé depuis \(Int(list[i].retryDelay)) s, renvoi vers \(key.prefix(8)) (envoi \(list[i].sends)/\(Self.maxPrivateSends))")
                break // un fichier à la fois : pas deux trains en même temps
            }
            if changed { unackedPrivate[key] = list }
        }
    }

    /// Nouvelle session : ce qui a été chiffré avec l'ancienne et n'a pas été
    /// accusé est peut-être perdu (l'officiel jette sa session dès qu'il en
    /// renégocie une). On le renvoie ; l'officiel ignore les doublons
    /// (même identifiant de message, même identifiant stable de média).
    private func resendUnacked(with session: NoisePeerSession, to peerID: PeerID, now: Date) {
        let key = peerID.id
        guard var list = unackedPrivate[key], !list.isEmpty else { return }
        let current = ObjectIdentifier(session)
        list.removeAll { now.timeIntervalSince($0.firstSent) >= Self.unackedLifetime || $0.sends >= Self.maxPrivateSends }
        for i in list.indices where list[i].session != current {
            guard sendEncrypted(list[i].payload, with: session, to: peerID, now: now) else { continue }
            list[i].session = current
            list[i].sends += 1
            list[i].lastSent = now
            let kind = list[i].payload.first == NoisePayloadType.privateFile.rawValue ? "fichier" : "message"
            MeshDiagnostics.shared.log("↻ renvoi \(kind) non accusé vers \(key.prefix(8)) (envoi \(list[i].sends)/\(Self.maxPrivateSends))")
        }
        unackedPrivate[key] = list.isEmpty ? nil : list
    }

    // MARK: - Recul des poignées de main

    func mayStartHandshake(with key: String, now: Date) -> Bool {
        guard let attempt = handshakeAttempts[key] else { return true }
        let elapsed = now.timeIntervalSince(attempt.last)
        if elapsed >= Self.handshakeAttemptMemory { return true }
        let delay = Self.handshakeRetryDelays[min(max(attempt.count - 1, 0), Self.handshakeRetryDelays.count - 1)]
        return elapsed >= delay
    }

    private func recordHandshakeAttempt(_ key: String, now: Date) {
        let previous = handshakeAttempts[key]
        let fresh = previous.map { now.timeIntervalSince($0.last) >= Self.handshakeAttemptMemory } ?? true
        handshakeAttempts[key] = (now, fresh ? 1 : (previous?.count ?? 0) + 1)
    }

    private func sendEncrypted(_ payload: Data, with session: NoisePeerSession, to peerID: PeerID, now: Date) -> Bool {
        guard let ciphertext = try? session.encrypt(payload) else { return false }
        let isFile = payload.first == NoisePayloadType.privateFile.rawValue
        if isFile {
            MeshDiagnostics.shared.log("→ fichier privé chiffré vers \(peerID.id.prefix(8)) (\(ciphertext.count) o, v\(ciphertext.count > 60_000 ? 2 : 1))")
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
            // v1 tant que la longueur tient sur 2 octets, fichiers privés compris :
            // c'est ainsi que partaient les vocaux quand l'officiel les recevait
            // (avant le 19/12 8h). Depuis le passage en v2, plus rien n'arrive
            // chez lui. v2 seulement au-delà de 60 Ko.
            version: payload.count > 60_000 ? 2 : 1)
        markSeen(Self.messageID(for: packet), now: now)
        delegate?.meshEngine(self, broadcast: packet, excluding: nil, delayMs: 0)
    }

    private func startHandshake(with peerID: PeerID, now: Date) {
        guard let (session, message1) = try? NoisePeerSession.initiate(localStatic: identity.noiseKey, now: now) else { return }
        sessions[peerID.id] = session
        recordHandshakeAttempt(peerID.id, now: now)
        MeshDiagnostics.shared.log("→ handshake vers \(peerID.id.prefix(8)) (essai \(handshakeAttempts[peerID.id]?.count ?? 1))")
        sendDirected(type: .noiseHandshake, payload: message1, to: peerID, now: now)
    }

    /// Le pair est à portée (il vient de s'annoncer) et des messages l'attendent :
    /// si la poignée de main n'a pas abouti, on la relance sans attendre
    /// l'expiration de 20 s (le premier message a pu se perdre sur un lien qui
    /// s'est refermé). L'officiel s'annonce toutes les 4 s : le recul
    /// (`handshakeRetryDelays`) évite de dépasser sa limite de 10 par minute.
    func resumeHandshakeIfWaiting(for peerID: PeerID, now: Date) {
        let key = peerID.id
        guard let queued = pendingPrivate[key], !queued.isEmpty else { return }
        if let session = sessions[key] {
            if session.isEstablished { return }
            guard now.timeIntervalSince(session.startedAt) >= Self.handshakeRetryDelays[0] else { return }
        }
        guard mayStartHandshake(with: key, now: now) else { return }
        MeshDiagnostics.shared.log("↻ poignée de main relancée vers \(key.prefix(8)) (\(queued.count) en attente)")
        startHandshake(with: peerID, now: now)
    }

    /// Relance les poignées de main bloquées (à appeler périodiquement).
    public func retryStalledHandshakes(now: Date = Date()) {
        retryUnackedFiles(now: now)
        for (key, session) in sessions where session.isStale(now: now) {
            sessions[key] = nil
            guard let queued = pendingPrivate[key], !queued.isEmpty else { continue }
            let peerID = PeerID(str: key)
            if knownPeers.contains(where: { $0.peerID == peerID }) {
                // Sinon la prochaine annonce du pair la relancera.
                if mayStartHandshake(with: key, now: now) { startHandshake(with: peerID, now: now) }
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
                    MeshDiagnostics.shared.log("  ⇄ poignées de main croisées avec \(key.prefix(8)) : on garde la nôtre")
                    return
                }
                let (session, message2) = try NoisePeerSession.respond(
                    to: message, localStatic: identity.noiseKey, now: now)
                sessions[key] = session
                sendDirected(type: .noiseHandshake, payload: message2, to: sender, now: now)
                return
            }

            guard let session = sessions[key], !session.isEstablished else {
                MeshDiagnostics.shared.log("  ✗ suite de poignée de main de \(key.prefix(8)) ignorée : aucune tentative en cours")
                return
            }
            let reply = try session.continueHandshake(with: message)
            if let reply = reply {
                sendDirected(type: .noiseHandshake, payload: reply, to: sender, now: now)
            }
            if session.isEstablished { sessionDidEstablish(session, with: sender, now: now) }
        } catch {
            // Typiquement : réponse à une tentative plus ancienne que la nôtre.
            MeshDiagnostics.shared.log("  ✗ poignée de main avec \(key.prefix(8)) rejetée (\(message.count) o) : session abandonnée")
            sessions[key] = nil
            earlyCiphertext[key] = nil
        }
    }

    private func sessionDidEstablish(_ session: NoisePeerSession, with peerID: PeerID, now: Date) {
        // La clé authentifiée par Noise doit correspondre à l'identifiant du pair.
        guard let remote = session.remoteStaticKey, PeerID(publicKey: remote).id == peerID.id else {
            sessions[peerID.id] = nil
            return
        }
        handshakeAttempts[peerID.id] = nil
        MeshDiagnostics.shared.log("✓ session chiffrée établie avec \(peerID.id.prefix(8))")
        delegate?.meshEngine(self, didProduce: .sessionEstablished(peerID))
        sendAuthenticatedPeerState(with: session, to: peerID, now: now)
        for early in earlyCiphertext.removeValue(forKey: peerID.id) ?? [] {
            handleEncrypted(early, now: now)   // ceux d'une ancienne session échouent sans conséquence
        }
        resendUnacked(with: session, to: peerID, now: now)
        let queued = pendingPrivate.removeValue(forKey: peerID.id) ?? []
        for item in queued {
            let ok = sendEncrypted(item.payload, with: session, to: peerID, now: now)
            if ok, !item.id.isEmpty {
                trackUnacked(id: item.id, payload: item.payload, session: session, peer: peerID.id, now: now)
            }
            if !item.id.isEmpty {
                delegate?.meshEngine(self, didProduce: .deliveryUpdate(
                    messageID: item.id, peerID: peerID, state: ok ? .sent : .failed))
            }
        }
    }

    func handleEncrypted(_ packet: BitchatPacket, now: Date) {
        let sender = PeerID(hexData: packet.senderID)
        guard let session = sessions[sender.id], session.isEstablished else {
            handleEncryptedWithoutSession(packet, from: sender, now: now)
            return
        }
        guard let plaintext = try? session.decrypt(packet.payload),
              let payload = NoisePayload.decode(plaintext) else {
            logUndecryptable("✗ message chiffré de \(sender.id.prefix(8)) illisible avec la session actuelle", key: sender.id, now: now)
            return
        }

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
                MeshDiagnostics.shared.log("✓ accusé « reçu » de \(sender.id.prefix(8)) pour \(id.hasPrefix("media-") ? "photo/vocal" : "message") \(id.prefix(10))")
                let file = acknowledge(id, from: sender.id)
                delegate?.meshEngine(self, didProduce: .deliveryUpdate(messageID: file ?? id, peerID: sender, state: .delivered))
            }
        case .readReceipt?:
            if let id = String(data: payload.data, encoding: .utf8) {
                acknowledge(id, from: sender.id)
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

    /// Le pair chiffre pour une session qu'on n'a pas (ex. iOS a relancé
    /// RetroBitchat : les sessions sont en mémoire). Comme l'officiel dans le
    /// même cas, on relance la poignée de main, sinon il continuerait d'écrire
    /// dans le vide. Si une poignée de main est déjà en cours, elle suffit.
    private func handleEncryptedWithoutSession(_ packet: BitchatPacket, from sender: PeerID, now: Date) {
        let key = sender.id
        if let pending = sessions[key] {
            // Poignée de main en cours : le message 3 peut arriver après les
            // premiers chiffrés (deux liens, fragments). Comme l'officiel, on en
            // garde quelques-uns pour les relire une fois la session établie.
            if !pending.isEstablished, (earlyCiphertext[key]?.count ?? 0) < Self.maxEarlyCiphertext {
                earlyCiphertext[key, default: []].append(packet)
            }
            return
        }
        guard noiseKeyDirectory[key] != nil else {
            logUndecryptable("✗ chiffré de \(key.prefix(8)) ignoré : pair inconnu (pas encore d'annonce)", key: key, now: now)
            return
        }
        guard mayStartHandshake(with: key, now: now) else { return }
        MeshDiagnostics.shared.log("⚠ chiffré reçu de \(key.prefix(8)) sans session : poignée de main lancée")
        startHandshake(with: sender, now: now)
    }

    private func logUndecryptable(_ text: String, key: String, now: Date) {
        if let last = lastUndecryptableLog[key], now.timeIntervalSince(last) < 10 { return }
        lastUndecryptableLog[key] = now
        MeshDiagnostics.shared.log(text)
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
