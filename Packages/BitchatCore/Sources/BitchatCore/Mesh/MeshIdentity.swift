//
// MeshIdentity.swift
// BitchatCore (RetroBitchat)
//
// Identité locale sur le mesh, au même format que bitchat :
//   - clé statique Noise X25519 → PeerID = 8 premiers octets de SHA-256(clé publique) ;
//   - clé de signature Ed25519 séparée, annoncée dans le paquet announce.
//

import Foundation

public struct MeshIdentity {
    let noiseKey: X25519PrivateKey
    let signingKey: Ed25519PrivateKey
    public var nickname: String

    /// Nouvelle identité aléatoire.
    public init(nickname: String) {
        self.noiseKey = X25519PrivateKey()
        self.signingKey = Ed25519PrivateKey()
        self.nickname = nickname
    }

    /// Identité restaurée depuis le trousseau (graines de 32 octets).
    public init(noiseSeed: Data, signingSeed: Data, nickname: String) throws {
        self.noiseKey = try X25519PrivateKey(rawRepresentation: noiseSeed)
        self.signingKey = try Ed25519PrivateKey(rawRepresentation: signingSeed)
        self.nickname = nickname
    }

    /// Graines à stocker dans le trousseau pour retrouver la même identité.
    public var noiseSeed: Data { noiseKey.rawRepresentation }
    public var signingSeed: Data { signingKey.rawRepresentation }

    public var noisePublicKey: Data { noiseKey.publicKey.rawRepresentation }
    public var signingPublicKey: Data { signingKey.publicKey.rawRepresentation }

    /// Identifiant mesh (16 caractères hexadécimaux).
    public var peerID: PeerID { PeerID(publicKey: noisePublicKey) }

    /// Les 8 octets envoyés dans le champ `senderID` des paquets.
    public var peerIDData: Data { Data(hexString: peerID.id) ?? Data(repeating: 0, count: 8) }

    /// Empreinte complète (SHA-256 de la clé Noise), pour vérifier un contact de vive voix.
    public var fingerprint: String { noisePublicKey.sha256Hash().hexEncodedString() }

    func sign(_ packet: BitchatPacket) -> BitchatPacket? {
        guard let preimage = packet.toBinaryDataForSigning() else { return nil }
        var signed = packet
        signed.signature = signingKey.signature(for: preimage)
        return signed
    }
}
