//
// MeshEngine+Files.swift
// BitchatCore (RetroBitchat)
//
// Fichiers sur le mesh (photos, messages vocaux), compatibles bitchat :
//   - public : paquet FILE_TRANSFER 0x22 (format v2), signé, diffusé ;
//   - privé : NoisePayload 0x20 dans la session Noise, paquet 0x11 en v2.
// Le contenu est un BitchatFilePacket (nom, taille, MIME, données) et part
// en fragments. Limite : 1 Mio, mais en pratique le BLE d'un vieil iPhone
// avance à quelques Ko/s : l'interface compresse fortement.
//

import Foundation

// L'identifiant stable des médias privés (PrivateMediaMessageIdentity) vient
// tel quel de bitchat, dans BitchatFilePacket.swift.

public struct MeshFile: Equatable {
    public let id: String
    public let senderID: PeerID
    public let senderNickname: String
    public let fileName: String
    public let mimeType: String
    public let content: Data
    public let timestamp: Date
    public let isOwn: Bool
    /// nil = salon public ; sinon le correspondant de la conversation privée.
    public let privatePeer: PeerID?

    public var isImage: Bool { mimeType.hasPrefix("image/") }
    public var isAudio: Bool { mimeType.hasPrefix("audio/") }
}

extension MeshEngine {

    /// Envoie un fichier à tout le salon.
    @discardableResult
    public func sendPublicFile(_ content: Data, fileName: String, mimeType: String, now: Date = Date()) -> MeshFile? {
        let file = BitchatFilePacket(fileName: fileName, fileSize: UInt64(content.count),
                                     mimeType: mimeType, content: content)
        guard content.count <= FileTransferLimits.maxPayloadBytes, let payload = file.encode() else { return nil }
        let base = BitchatPacket(type: MessageType.fileTransfer.rawValue, senderID: identity.peerIDData,
                                 recipientID: nil, timestamp: UInt64(now.timeIntervalSince1970 * 1000),
                                 payload: payload, signature: nil, ttl: RelayPolicy.maxTTL, version: 2)
        guard let signed = identity.sign(base) else { return nil }
        markSeen(Self.messageID(for: signed), now: now)
        syncStore.record(signed, now: now)
        MeshDiagnostics.shared.log("→ fichier public \(mimeType) (\(content.count) o)")
        delegate?.meshEngine(self, broadcast: signed, excluding: nil, delayMs: 0)
        return MeshFile(id: Self.messageID(for: signed), senderID: identity.peerID,
                        senderNickname: identity.nickname, fileName: fileName, mimeType: mimeType,
                        content: content, timestamp: now, isOwn: true, privatePeer: nil)
    }

    /// Envoie un fichier chiffré à un pair (session Noise ouverte au besoin).
    @discardableResult
    public func sendPrivateFile(_ content: Data, fileName: String, mimeType: String,
                                to peerID: PeerID, now: Date = Date()) -> MeshFile? {
        let file = BitchatFilePacket(fileName: fileName, fileSize: UInt64(content.count),
                                     mimeType: mimeType, content: content)
        guard content.count <= FileTransferLimits.maxPayloadBytes, let tlv = file.encode() else { return nil }
        let payload = NoisePayload(type: .privateFile, data: tlv).encode()
        // Même identifiant que celui que le destinataire renverra dans son accusé.
        let id = PrivateMediaMessageIdentity.stableID(senderPeerID: identity.peerID, recipientPeerID: peerID,
                                                      fileName: fileName) ?? UUID().uuidString
        _ = deliverPrivatePayload(payload, messageID: id, to: peerID, now: now)
        return MeshFile(id: id, senderID: identity.peerID, senderNickname: identity.nickname,
                        fileName: fileName, mimeType: mimeType, content: content, timestamp: now,
                        isOwn: true, privatePeer: peerID)
    }

    // MARK: - Réception

    @discardableResult
    func handlePublicFile(_ packet: BitchatPacket) -> Bool {
        let isBroadcast = packet.recipientID.map { $0.allSatisfy { $0 == 0xFF } } ?? true
        let sender = PeerID(hexData: packet.senderID)
        if !isBroadcast {
            if packet.recipientID == identity.peerIDData { handleSignedDirectFile(packet, from: sender) }
            return false  // fichier dirigé : jamais gardé pour le rattrapage public
        }
        guard let peer = knownPeers.first(where: { $0.peerID == sender }) else {
            MeshDiagnostics.shared.log("  ✗ fichier public rejeté : expéditeur \(sender.id.prefix(8)) inconnu")
            return false
        }
        guard verify(packet, signingKey: peer.signingPublicKey) else {
            MeshDiagnostics.shared.log("  ✗ fichier public rejeté : signature invalide (v\(packet.version), \(packet.payload.count) o, \(Self.describeSignatureCheck(packet)))")
            return false
        }
        guard let file = BitchatFilePacket.decode(packet.payload) else {
            MeshDiagnostics.shared.log("  ✗ fichier public rejeté : contenu illisible (\(packet.payload.prefix(8).hexEncodedString()))")
            return false
        }
        MeshDiagnostics.shared.log("  ✓ fichier public reçu : \(file.fileName ?? "?") \(file.mimeType ?? "?") \(file.content.count) o")
        delegate?.meshEngine(self, didProduce: .file(MeshFile(
            id: Self.messageID(for: packet), senderID: sender, senderNickname: peer.nickname,
            fileName: Self.safeFileName(file.fileName), mimeType: file.mimeType ?? "application/octet-stream",
            content: file.content, timestamp: Date(timeIntervalSince1970: TimeInterval(packet.timestamp) / 1000),
            isOwn: false, privatePeer: nil)))
        return true
    }

    /// Fichier privé « hérité » de bitchat : FILE_TRANSFER dirigé vers nous,
    /// signé mais pas chiffré (l'officiel l'envoie ainsi, après accord de son
    /// utilisateur, quand il n'a pas pu confirmer le chiffrement des médias).
    private func handleSignedDirectFile(_ packet: BitchatPacket, from sender: PeerID) {
        guard let peer = knownPeers.first(where: { $0.peerID == sender }) else {
            MeshDiagnostics.shared.log("  ✗ fichier privé (non chiffré) rejeté : pair inconnu")
            return
        }
        guard verify(packet, signingKey: peer.signingPublicKey) else {
            MeshDiagnostics.shared.log("  ✗ fichier privé (non chiffré) rejeté : signature invalide (v\(packet.version), \(Self.describeSignatureCheck(packet)))")
            return
        }
        guard let file = BitchatFilePacket.decode(packet.payload) else {
            MeshDiagnostics.shared.log("  ✗ fichier privé (non chiffré) rejeté : contenu illisible")
            return
        }
        MeshDiagnostics.shared.log("  ✓ fichier privé (non chiffré) reçu : \(file.fileName ?? "?") \(file.mimeType ?? "?") \(file.content.count) o")
        delegate?.meshEngine(self, didProduce: .file(MeshFile(
            id: Self.messageID(for: packet), senderID: sender, senderNickname: peer.nickname,
            fileName: Self.safeFileName(file.fileName), mimeType: file.mimeType ?? "application/octet-stream",
            content: file.content, timestamp: Date(timeIntervalSince1970: TimeInterval(packet.timestamp) / 1000),
            isOwn: false, privatePeer: sender)))
    }

    func handlePrivateFile(_ data: Data, from sender: PeerID, timestamp: UInt64) {
        guard let file = BitchatFilePacket.decode(data) else {
            MeshDiagnostics.shared.log("  ✗ fichier privé chiffré illisible (\(data.count) o)")
            return
        }
        MeshDiagnostics.shared.log("  ✓ fichier privé chiffré reçu : \(file.fileName ?? "?") \(file.mimeType ?? "?") \(file.content.count) o")
        let stable = PrivateMediaMessageIdentity.stableID(senderPeerID: sender, recipientPeerID: identity.peerID,
                                                          fileName: file.fileName)
        if let stable = stable {
            // Accusé « reçu », comme bitchat pour les médias privés.
            let ack = NoisePayload(type: .delivered, data: Data(stable.utf8)).encode()
            _ = deliverPrivatePayload(ack, messageID: nil, to: sender, now: Date())
        }
        delegate?.meshEngine(self, didProduce: .file(MeshFile(
            id: stable ?? UUID().uuidString, senderID: sender, senderNickname: nickname(for: sender),
            fileName: Self.safeFileName(file.fileName), mimeType: file.mimeType ?? "application/octet-stream",
            content: file.content, timestamp: Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000),
            isOwn: false, privatePeer: sender)))
    }

    /// Détail du contrôle de signature pour le journal : drapeaux et tailles des préimages.
    static func describeSignatureCheck(_ packet: BitchatPacket) -> String {
        let sizes = packet.signingPreimagesForVerification().map { String($0.count) }.joined(separator: "/")
        var compressed = false
        if case .compressed? = packet.wirePayload { compressed = true }
        return "signée \(packet.signature != nil ? "oui" : "non"), route \(packet.route?.count ?? 0), compressé \(compressed ? "oui" : "non"), préimages \(sizes) o"
    }

    /// Nom de fichier sans chemin ni caractères dangereux.
    static func safeFileName(_ name: String?) -> String {
        let leaf = ((name ?? "fichier") as NSString).lastPathComponent
        let cleaned = leaf.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != "\\" }
        let result = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        return result.isEmpty || result.hasPrefix(".") ? "fichier" : String(result.prefix(80))
    }
}
