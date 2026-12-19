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

/// Identifiant stable d'un média privé, identique à bitchat : sert d'accusé
/// de réception. N'existe que pour les noms « img_<UUID>.jpg » et
/// « voice_<UUID ou 16 hex>.m4a ».
public enum PrivateMediaMessageIdentity {
    static let domain = Data("bitchat-private-media-message-v1".utf8)

    public static func stableID(senderPeerID: PeerID, recipientPeerID: PeerID, fileName: String?) -> String? {
        guard let fileName = fileName, !fileName.isEmpty else { return nil }
        let leafName = (fileName as NSString).lastPathComponent
        guard leafName == fileName else { return nil }
        let path = leafName as NSString
        let stem = path.deletingPathExtension
        let ext = path.pathExtension.lowercased()
        if stem.hasPrefix("img_") {
            guard ext == "jpg" || ext == "jpeg" else { return nil }
        } else if stem.hasPrefix("voice_") {
            guard ext == "m4a" else { return nil }
        } else {
            return nil
        }
        let token = stem.split(separator: "_").last.map(String.init)
        let hasUUID = token.flatMap(UUID.init(uuidString:)) != nil
        let burst = stem.hasPrefix("voice_") ? String(stem.dropFirst("voice_".count)) : ""
        let hasBurst = burst.count == 16 && burst.allSatisfy(\.isHexDigit)
        guard hasUUID || hasBurst else { return nil }

        var input = domain
        for field in [senderPeerID.id, recipientPeerID.id, leafName].map({ Data($0.utf8) }) {
            var length = UInt32(field.count).bigEndian
            withUnsafeBytes(of: &length) { input.append(contentsOf: $0) }
            input.append(field)
        }
        return "media-" + String(input.sha256Hash().hexEncodedString().prefix(32))
    }
}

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
        guard let peer = knownPeers.first(where: { $0.peerID == sender }),
              verify(packet, signingKey: peer.signingPublicKey),
              let file = BitchatFilePacket.decode(packet.payload) else { return false }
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
        guard let peer = knownPeers.first(where: { $0.peerID == sender }),
              verify(packet, signingKey: peer.signingPublicKey),
              let file = BitchatFilePacket.decode(packet.payload) else {
            MeshDiagnostics.shared.log("  ✗ fichier privé (non chiffré) rejeté : pair inconnu ou signature invalide")
            return
        }
        delegate?.meshEngine(self, didProduce: .file(MeshFile(
            id: Self.messageID(for: packet), senderID: sender, senderNickname: peer.nickname,
            fileName: Self.safeFileName(file.fileName), mimeType: file.mimeType ?? "application/octet-stream",
            content: file.content, timestamp: Date(timeIntervalSince1970: TimeInterval(packet.timestamp) / 1000),
            isOwn: false, privatePeer: sender)))
    }

    func handlePrivateFile(_ data: Data, from sender: PeerID, timestamp: UInt64) {
        guard let file = BitchatFilePacket.decode(data) else { return }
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

    /// Nom de fichier sans chemin ni caractères dangereux.
    static func safeFileName(_ name: String?) -> String {
        let leaf = ((name ?? "fichier") as NSString).lastPathComponent
        let cleaned = leaf.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != "\\" }
        let result = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespaces)
        return result.isEmpty || result.hasPrefix(".") ? "fichier" : String(result.prefix(80))
    }
}
