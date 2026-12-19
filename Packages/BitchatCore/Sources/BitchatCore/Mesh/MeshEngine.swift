//
// MeshEngine.swift
// BitchatCore (RetroBitchat)
//
// Cœur du mesh, indépendant du Bluetooth (testable) :
//   - construit et signe les paquets announce / message public / leave ;
//   - traite les paquets reçus : déduplication, réassemblage des fragments,
//     vérification des signatures, suivi des pairs ;
//   - décide des relais (RelayPolicy) pour faire circuler le trafic des autres,
//     y compris celui qu'on ne sait pas encore lire (DMs, fichiers…).
//
// Pas thread-safe : l'appelant sérialise tous les appels sur une même file.
//

import Foundation

public typealias MeshLinkID = String

public struct MeshPeer: Equatable {
    public let peerID: PeerID
    public internal(set) var nickname: String
    public let noisePublicKey: Data
    public let signingPublicKey: Data
    public internal(set) var lastSeen: Date

    /// Empreinte SHA-256 de la clé Noise (vérification de vive voix).
    public var fingerprint: String { noisePublicKey.sha256Hash().hexEncodedString() }
}

public struct MeshPublicMessage: Equatable {
    public let id: String
    public let senderID: PeerID
    public let senderNickname: String
    public let text: String
    public let timestamp: Date
    public let isOwn: Bool
}

public enum MeshDeliveryState: Equatable {
    case sending      // en attente de session Noise
    case sent         // chiffré et envoyé sur le mesh
    case carried      // confié au courrier (destinataire hors de portée)
    case delivered    // accusé de réception reçu
    case read         // lu par le destinataire
    case failed
}

public struct MeshPrivateMessage: Equatable {
    public let id: String
    /// Le correspondant (destinataire si `isOwn`, expéditeur sinon).
    public let peerID: PeerID
    public let peerNickname: String
    public let text: String
    public let timestamp: Date
    public let isOwn: Bool
    public var state: MeshDeliveryState
}

public enum MeshEvent: Equatable {
    case peerUpdated(MeshPeer)
    case peerLeft(PeerID)
    case publicMessage(MeshPublicMessage)
    case privateMessage(MeshPrivateMessage)
    case deliveryUpdate(messageID: String, peerID: PeerID, state: MeshDeliveryState)
    case sessionEstablished(PeerID)
    case file(MeshFile)
}

public protocol MeshEngineDelegate: AnyObject {
    /// Envoyer `packet` sur tous les liens sauf `excluding`, après `delayMs`.
    /// Le transport découpe en fragments selon chaque lien (MeshFraming).
    func meshEngine(_ engine: MeshEngine, broadcast packet: BitchatPacket,
                    excluding link: MeshLinkID?, delayMs: Int)
    func meshEngine(_ engine: MeshEngine, didProduce event: MeshEvent)
    /// Envoyer `packet` sur un seul lien (réponses de synchronisation).
    func meshEngine(_ engine: MeshEngine, send packet: BitchatPacket, to link: MeshLinkID)
}

public final class MeshEngine {

    public static let maxMessageLength = 60_000

    /// Capacités annoncées, comme bitchat : on gère les médias privés chiffrés
    /// (NoisePayload 0x20). Rien d'autre tant que ce n'est pas implémenté.
    static let localCapabilities: PeerCapabilities = [.privateMedia]
    static let dedupMaxCount = 1000
    static let dedupMaxAge: TimeInterval = 300

    public private(set) var identity: MeshIdentity
    public weak var delegate: MeshEngineDelegate?

    /// Nombre de liens BLE directs (mis à jour par le transport), pour la politique de relais.
    public var directLinkCount = 0

    /// Paquets relayés pour les autres depuis le lancement (statistique du mode relais).
    public private(set) var relayedCount = 0

    private var peers: [String: MeshPeer] = [:]
    private var seen: [String: Date] = [:]
    private var seenOrder: [String] = []
    private let assembler = FragmentAssembler()

    // Messages privés
    var sessions: [String: NoisePeerSession] = [:]
    var pendingPrivate: [String: [(id: String, payload: Data)]] = [:]
    /// Dernière poignée de main lancée par nous, par pair (recul progressif :
    /// l'officiel n'accepte que 10 messages de poignée de main par minute et par pair).
    var handshakeAttempts: [String: (last: Date, count: Int)] = [:]
    /// Messages et fichiers privés envoyés mais pas encore accusés, renvoyés
    /// si la session change (l'officiel renégocie quand le lien BLE se rouvre).
    var unackedPrivate: [String: [UnackedPrivate]] = [:]
    /// Dernier signalement « chiffré illisible » par pair (journal non inondé).
    var lastUndecryptableLog: [String: Date] = [:]
    /// Chiffrés reçus pendant la poignée de main, relus une fois la session établie.
    var earlyCiphertext: [String: [BitchatPacket]] = [:]

    // Synchronisation
    var syncStore = SyncStore()
    var lastSyncRequest: [Int: Date] = [:]
    var syncResponses: [MeshLinkID: [Date]] = [:]

    // Courrier
    var courierMailbox = CourierMailbox()
    var openedCourierIDs: Set<String> = []
    /// Clés Noise des pairs déjà vus (gardées après leur départ, pour le courrier).
    var noiseKeyDirectory: [String: Data] = [:]

    public init(identity: MeshIdentity) {
        self.identity = identity
    }

    public var knownPeers: [MeshPeer] {
        peers.values.sorted { $0.nickname.lowercased() < $1.nickname.lowercased() }
    }

    public func setNickname(_ nickname: String) {
        identity.nickname = nickname
    }

    // MARK: - Envoi

    public func sendAnnounce() {
        let announce = AnnouncementPacket(
            nickname: identity.nickname,
            noisePublicKey: identity.noisePublicKey,
            signingPublicKey: identity.signingPublicKey,
            directNeighbors: nil,
            capabilities: Self.localCapabilities)
        guard let payload = announce.encode() else { return }
        broadcastOwn(type: .announce, payload: payload)
    }

    /// Envoie un message public. Renvoie le message local à afficher, ou nil si refusé.
    @discardableResult
    public func sendPublicMessage(_ text: String, now: Date = Date()) -> MeshPublicMessage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= Self.maxMessageLength,
              let packet = broadcastOwn(type: .message, payload: Data(trimmed.utf8), now: now) else { return nil }
        return MeshPublicMessage(id: Self.messageID(for: packet), senderID: identity.peerID,
                                 senderNickname: identity.nickname, text: trimmed,
                                 timestamp: now, isOwn: true)
    }

    public func sendLeave() {
        broadcastOwn(type: .leave, payload: Data())
    }

    @discardableResult
    func broadcastOwn(type: MessageType, payload: Data, now: Date = Date()) -> BitchatPacket? {
        let base = BitchatPacket(
            type: type.rawValue,
            senderID: identity.peerIDData,
            recipientID: nil,
            timestamp: UInt64(now.timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: RelayPolicy.maxTTL)
        guard let signed = identity.sign(base) else { return nil }
        markSeen(Self.messageID(for: signed), now: now)
        syncStore.record(signed, now: now)
        MeshDiagnostics.shared.log("→ \(MeshDiagnostics.typeName(type.rawValue)) (\(payload.count) o)")
        delegate?.meshEngine(self, broadcast: signed, excluding: nil, delayMs: 0)
        return signed
    }

    // MARK: - Réception

    /// Traite une trame reçue sur un lien.
    public func receive(_ data: Data, from link: MeshLinkID, now: Date = Date()) {
        guard let packet = BinaryProtocol.decode(data) else {
            MeshDiagnostics.shared.log("✗ trame illisible (\(data.count) o, début \(data.prefix(4).hexEncodedString())) sur \(link.prefix(10))")
            return
        }
        handle(packet, from: link, now: now, depth: 0, relay: true)
    }

    private func handle(_ packet: BitchatPacket, from link: MeshLinkID, now: Date, depth: Int, relay: Bool) {
        let senderIsSelf = packet.senderID == identity.peerIDData
        if senderIsSelf { return }  // notre propre paquet, revenu par un autre chemin

        let id = Self.messageID(for: packet)
        guard !isSeen(id, now: now) else { return }
        markSeen(id, now: now)
        if packet.type != MessageType.fragment.rawValue {
            MeshDiagnostics.shared.log("← \(MeshDiagnostics.typeName(packet.type)) de \(packet.senderID.hexEncodedString().prefix(8)) (\(packet.payload.count) o, ttl \(packet.ttl)\(depth > 0 ? ", réassemblé" : ""))")
        }

        let recipientIsSelf = packet.recipientID == identity.peerIDData

        switch MessageType(rawValue: packet.type) {
        case .requestSync?:
            // TTL 0 : vient forcément d'un voisin direct, même si elle est arrivée fragmentée.
            handleSyncRequest(packet, from: link, now: now)
        case .fragment?:
            if relay { syncStore.record(packet, now: now) }
            if depth < 2, let whole = assembler.add(packet, now: now),
               let inner = BinaryProtocol.decode(whole) {
                // On relaie les fragments eux-mêmes, pas le paquet réassemblé.
                handle(inner, from: link, now: now, depth: depth + 1, relay: false)
            }
        case .announce?:
            if handleAnnounce(packet, now: now) { syncStore.record(packet, now: now) }
        case .message?:
            if handlePublicMessage(packet) { syncStore.record(packet, now: now) }
        case .leave?:
            handleLeave(packet)
        case .noiseHandshake? where recipientIsSelf:
            handleHandshake(packet, now: now)
        case .noiseEncrypted? where recipientIsSelf:
            handleEncrypted(packet, now: now)
        case .fileTransfer?:
            if handlePublicFile(packet) { syncStore.record(packet, now: now) }
        case .courierEnvelope? where recipientIsSelf:
            handleCourier(packet, now: now)
        default:
            break  // non géré ici, mais relayé pour les autres clients
        }

        guard relay else { return }
        let decision = RelayPolicy.decide(for: packet, senderIsSelf: senderIsSelf,
                                          recipientIsSelf: recipientIsSelf, degree: directLinkCount)
        guard decision.shouldRelay else { return }
        var forwarded = packet
        forwarded.ttl = decision.newTTL
        relayedCount += 1
        delegate?.meshEngine(self, broadcast: forwarded, excluding: link, delayMs: decision.delayMs)
    }

    @discardableResult
    private func handleAnnounce(_ packet: BitchatPacket, now: Date) -> Bool {
        let ok = acceptAnnounce(packet, now: now)
        if !ok { MeshDiagnostics.shared.log("  ✗ announce rejeté (format, identifiant ou signature)") }
        return ok
    }

    private func acceptAnnounce(_ packet: BitchatPacket, now: Date) -> Bool {
        guard let announce = AnnouncementPacket.decode(from: packet.payload),
              announce.noisePublicKey.count == 32,
              // L'identifiant doit découler de la clé Noise annoncée.
              case let claimed = PeerID(hexData: packet.senderID),
              PeerID(publicKey: announce.noisePublicKey).id == claimed.id,
              verify(packet, signingKey: announce.signingPublicKey) else { return false }

        let key = claimed.id
        if let existing = peers[key], existing.signingPublicKey != announce.signingPublicKey {
            return false  // clé de signature différente pour le même pair : on garde la première
        }
        let nickname = Self.sanitizedNickname(announce.nickname, fallback: String(key.prefix(8)))
        let peer = MeshPeer(peerID: claimed, nickname: nickname,
                            noisePublicKey: announce.noisePublicKey,
                            signingPublicKey: announce.signingPublicKey, lastSeen: now)
        let changed = peers[key].map { $0.nickname != peer.nickname } ?? true
        peers[key] = peer
        if changed { delegate?.meshEngine(self, didProduce: .peerUpdated(peer)) }
        noiseKeyDirectory[key] = announce.noisePublicKey
        handOverCourierMail(to: peer, now: now)
        resumeHandshakeIfWaiting(for: claimed, now: now)
        return true
    }

    @discardableResult
    private func handlePublicMessage(_ packet: BitchatPacket) -> Bool {
        let isBroadcast = packet.recipientID.map { $0.allSatisfy { $0 == 0xFF } } ?? true
        let claimed = PeerID(hexData: packet.senderID)
        if peers[claimed.id] == nil {
            MeshDiagnostics.shared.log("  ✗ message d'un pair inconnu (pas encore d'announce valide)")
        } else if let p = peers[claimed.id], !verify(packet, signingKey: p.signingPublicKey) {
            MeshDiagnostics.shared.log("  ✗ message : signature invalide")
        }
        guard isBroadcast,
              case let senderID = PeerID(hexData: packet.senderID),
              var peer = peers[senderID.id],
              // Comme bitchat : message public d'un pair inconnu ou mal signé = ignoré.
              verify(packet, signingKey: peer.signingPublicKey),
              let text = String(data: packet.payload, encoding: .utf8), !text.isEmpty else { return false }
        let timestamp = Date(timeIntervalSince1970: TimeInterval(packet.timestamp) / 1000)
        peer.lastSeen = max(peer.lastSeen, timestamp)
        peers[senderID.id] = peer
        let message = MeshPublicMessage(id: Self.messageID(for: packet), senderID: senderID,
                                        senderNickname: peer.nickname, text: text,
                                        timestamp: timestamp, isOwn: false)
        delegate?.meshEngine(self, didProduce: .publicMessage(message))
        return true
    }

    private func handleLeave(_ packet: BitchatPacket) {
        guard case let senderID = PeerID(hexData: packet.senderID),
              let peer = peers[senderID.id],
              verify(packet, signingKey: peer.signingPublicKey) else { return }
        peers[senderID.id] = nil
        delegate?.meshEngine(self, didProduce: .peerLeft(senderID))
    }

    /// Oublie les pairs silencieux depuis `interval` secondes.
    public func expirePeers(silentFor interval: TimeInterval, now: Date = Date()) {
        for (key, peer) in peers where now.timeIntervalSince(peer.lastSeen) > interval {
            peers[key] = nil
            delegate?.meshEngine(self, didProduce: .peerLeft(peer.peerID))
        }
    }

    // MARK: - Outils

    func verify(_ packet: BitchatPacket, signingKey: Data) -> Bool {
        guard let signature = packet.signature,
              let key = try? Ed25519PublicKey(rawRepresentation: signingKey) else { return false }
        return packet.signingPreimagesForVerification().contains { key.isValidSignature(signature, for: $0) }
    }

    /// Même identifiant de déduplication que bitchat.
    static func messageID(for packet: BitchatPacket) -> String {
        "\(packet.senderID.hexEncodedString())-\(packet.timestamp)-\(packet.type)-\(packet.payload.sha256PrefixHex(bytes: 4))"
    }

    private func isSeen(_ id: String, now: Date) -> Bool {
        guard let at = seen[id] else { return false }
        return now.timeIntervalSince(at) <= Self.dedupMaxAge
    }

    func markSeen(_ id: String, now: Date) {
        if seen[id] == nil { seenOrder.append(id) }
        seen[id] = now
        if seenOrder.count > Self.dedupMaxCount {
            let overflow = seenOrder.count - Self.dedupMaxCount
            for old in seenOrder.prefix(overflow) { seen[old] = nil }
            seenOrder.removeFirst(overflow)
        }
    }

    static func sanitizedNickname(_ raw: String, fallback: String) -> String {
        let cleaned = raw.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(32))
    }
}
