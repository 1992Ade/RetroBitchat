//
// MeshFraming.swift
// BitchatCore (RetroBitchat)
//
// Découpage d'un paquet en fragments (type 0x20) quand il dépasse la taille
// qu'un lien BLE accepte, et réassemblage côté réception. Format identique à
// bitchat :
//   charge utile d'un fragment = id (8) | index (2, BE) | total (2, BE) | type d'origine (1) | tranche
// La tranche vient du paquet d'origine encodé (avec bourrage) ; chaque
// fragment est envoyé sans bourrage.
//

import Foundation

public enum MeshFraming {

    /// Octets de cadre d'un fragment, comme `fragmentFrameOverhead` en amont.
    static let fragmentFrameOverhead = BinaryProtocol.v1HeaderSize
        + BinaryProtocol.senderIDSize + BinaryProtocol.recipientIDSize + 13
    static let minimumChunkSize = 64

    /// Comme bitchat : seuls les paquets Noise (poignée de main, chiffrés) sont
    /// bourrés ; le reste part à sa taille réelle, donc souvent en une seule trame.
    public static func padsFrame(_ type: UInt8) -> Bool {
        type == MessageType.noiseEncrypted.rawValue || type == MessageType.noiseHandshake.rawValue
    }

    /// Espacement entre fragments, comme bitchat (ms).
    public static func fragmentSpacingMs(for packet: BitchatPacket) -> Int {
        let directed = packet.recipientID.map { !$0.allSatisfy { $0 == 0xFF } } ?? false
        return directed ? 25 : 30
    }

    /// Trames prêtes à écrire sur un lien qui accepte au plus `linkLimit` octets.
    /// Plus grande valeur d'attribut BLE (spécification : 512 o). iOS annonce
    /// parfois davantage (514 o pour un MTU de 517), mais au-delà la valeur
    /// arrive tronquée chez le récepteur : toute la reconstitution du fichier
    /// échoue. L'officiel plafonne aussi à 512 (`bleMaxMTU`).
    public static let maxFrameBytes = 512

    public static func frames(for packet: BitchatPacket, linkLimit requestedLimit: Int) -> [Data] {
        let linkLimit = min(requestedLimit, maxFrameBytes)
        guard let whole = packet.toBinaryData(padding: padsFrame(packet.type)) else { return [] }
        if whole.count <= linkLimit { return [whole] }
        // Poignée de main : sa taille est fixée par Noise (32, 96, 64 o), le
        // bourrage ne cache rien. Sur un lien étroit (iPhone 5s : 182 o), il la
        // ferait fragmenter ; or l'officiel ne rattache une session au lien que
        // si le message qui l'établit est arrivé d'un seul bloc. Sinon il la
        // renégocie à chaque reconnexion (et jette ce qui était en vol).
        if packet.type == MessageType.noiseHandshake.rawValue,
           let bare = packet.toBinaryData(padding: false), bare.count <= linkLimit {
            return [bare]
        }
        let chunk = max(minimumChunkSize, linkLimit - fragmentFrameOverhead)
        return fragmentPackets(for: packet, encoded: whole, chunkSize: chunk)
            .compactMap { $0.toBinaryData(padding: false) }
    }

    static func fragmentPackets(for packet: BitchatPacket, encoded whole: Data, chunkSize: Int,
                                fragmentID: Data = CCRandom.bytes(8)) -> [BitchatPacket] {
        let total = (whole.count + chunkSize - 1) / chunkSize
        guard total > 0, total <= Int(UInt16.max) else { return [] }
        var result: [BitchatPacket] = []
        result.reserveCapacity(total)
        var offset = 0
        var index = 0
        while offset < whole.count {
            let end = min(offset + chunkSize, whole.count)
            var payload = Data(capacity: 13 + end - offset)
            payload.append(fragmentID)
            payload.append(UInt8(UInt16(index) >> 8)); payload.append(UInt8(UInt16(index) & 0xFF))
            payload.append(UInt8(UInt16(total) >> 8)); payload.append(UInt8(UInt16(total) & 0xFF))
            payload.append(packet.type)
            payload.append(whole[whole.startIndex + offset ..< whole.startIndex + end])
            result.append(BitchatPacket(
                type: MessageType.fragment.rawValue,
                senderID: packet.senderID,
                recipientID: packet.recipientID,
                timestamp: packet.timestamp,
                payload: payload,
                signature: nil,
                ttl: packet.ttl))
            offset = end
            index += 1
        }
        return result
    }
}

/// Réassemble les fragments reçus. Borne la mémoire : nombre d'assemblages
/// simultanés, taille totale, et âge maximum (les assemblages incomplets
/// expirent).
final class FragmentAssembler {
    private struct Assembly {
        var total: Int
        var originalType: UInt8
        var chunks: [Int: Data]
        var bytes: Int
        let started: Date
        var lastFragmentAt: Date
    }

    private var assemblies: [String: Assembly] = [:]
    let maxAssemblies: Int
    let maxBytesPerAssembly: Int
    let maxAge: TimeInterval

    /// Durée absolue maximale d'un assemblage, même s'il progresse.
    let hardMaxAge: TimeInterval

    /// Comme bitchat : un assemblage reste vivant tant que des fragments
    /// arrivent (`maxAge` depuis le dernier fragment). Une photo met plus de
    /// 30 s à traverser le Bluetooth d'un vieil iPhone.
    init(maxAssemblies: Int = 128, maxBytesPerAssembly: Int = 1_100_000,
         maxAge: TimeInterval = 30, hardMaxAge: TimeInterval = 600) {
        self.maxAssemblies = maxAssemblies
        self.maxBytesPerAssembly = maxBytesPerAssembly
        self.maxAge = maxAge
        self.hardMaxAge = hardMaxAge
    }

    /// Ajoute un fragment. Renvoie le paquet d'origine encodé quand il est complet.
    func add(_ packet: BitchatPacket, now: Date = Date()) -> Data? {
        let p = packet.payload
        guard p.count > 13 else { return nil }
        let base = p.startIndex
        let id = p[base ..< base + 8]
        let index = Int(p[base + 8]) << 8 | Int(p[base + 9])
        let total = Int(p[base + 10]) << 8 | Int(p[base + 11])
        let originalType = p[base + 12]
        let slice = Data(p[(base + 13)...])
        guard total > 0, index < total else { return nil }

        purge(now: now)
        let key = packet.senderID.hexEncodedString() + "-" + id.hexEncodedString()
        var assembly = assemblies[key] ?? Assembly(total: total, originalType: originalType,
                                                   chunks: [:], bytes: 0, started: now, lastFragmentAt: now)
        assembly.lastFragmentAt = now
        if assemblies[key] == nil && assemblies.count >= maxAssemblies { return nil }
        guard assembly.total == total, assembly.originalType == originalType else { return nil }
        if assembly.chunks[index] == nil {
            assembly.chunks[index] = slice
            assembly.bytes += slice.count
        }
        guard assembly.bytes <= maxBytesPerAssembly else {
            assemblies[key] = nil
            return nil
        }
        if assembly.chunks.count == total {
            assemblies[key] = nil
            var whole = Data(capacity: assembly.bytes)
            for i in 0..<total {
                guard let c = assembly.chunks[i] else { return nil }
                whole.append(c)
            }
            return whole
        }
        assemblies[key] = assembly
        return nil
    }

    private func purge(now: Date) {
        assemblies = assemblies.filter {
            now.timeIntervalSince($0.value.lastFragmentAt) <= maxAge
                && now.timeIntervalSince($0.value.started) <= hardMaxAge
        }
    }

    var pendingCount: Int { assemblies.count }
}
