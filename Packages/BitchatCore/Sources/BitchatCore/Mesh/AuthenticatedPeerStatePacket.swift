//
// AuthenticatedPeerStatePacket.swift — porté depuis bitchat (Protocols/Packets.swift, domaine public).
// État authentifié échangé dans la session Noise : capacités + clé de signature.
// C'est la « preuve » que l'officiel attend avant d'envoyer des médias privés chiffrés.
//

import Foundation

struct AuthenticatedPeerStatePacket: Equatable {
    static let currentVersion: UInt8 = 1
    static let signingPublicKeyLength = 32

    let capabilities: PeerCapabilities
    let signingPublicKey: Data

    private enum TLVType: UInt8 {
        case capabilities = 0x01
        case signingPublicKey = 0x02
    }

    func encode() -> Data? {
        guard signingPublicKey.count == Self.signingPublicKeyLength else { return nil }
        let capabilityBytes = capabilities.encoded()
        guard !capabilityBytes.isEmpty, capabilityBytes.count <= 8 else { return nil }

        var writer = TLVWriter(lengthWidth: .oneByte, prefix: Data([Self.currentVersion]))
        writer.append(TLVType.capabilities.rawValue, capabilityBytes)
        writer.append(TLVType.signingPublicKey.rawValue, signingPublicKey)
        return writer.data
    }

    static func decode(from data: Data) -> AuthenticatedPeerStatePacket? {
        guard data.first == Self.currentVersion else { return nil }

        var reader = TLVReader(data, lengthWidth: .oneByte, startOffset: 1)
        var capabilities: PeerCapabilities?
        var signingPublicKey: Data?

        loop: while true {
            switch reader.next() {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let typeRaw, let slice):
                guard let type = TLVType(rawValue: typeRaw) else { continue }
                let value = Data(slice)
                switch type {
                case .capabilities:
                    guard capabilities == nil,
                          !value.isEmpty,
                          value.count <= 8 else { return nil }
                    let decoded = PeerCapabilities(encoded: value)
                    guard decoded.encoded() == value else { return nil }
                    capabilities = decoded

                case .signingPublicKey:
                    guard signingPublicKey == nil,
                          value.count == Self.signingPublicKeyLength else { return nil }
                    signingPublicKey = value
                }
            }
        }

        guard let capabilities, let signingPublicKey else { return nil }
        return AuthenticatedPeerStatePacket(
            capabilities: capabilities,
            signingPublicKey: signingPublicKey
        )
    }
}
