//
// NoiseProtocolTests.swift
// BitchatCoreTests (RetroBitchat)
//
// Vérifie le Noise porté (Monocypher + CommonCrypto) :
//   - vecteurs officiels Noise_XX_25519_ChaChaPoly_SHA256 (cacophony, snow),
//     les mêmes que ceux du bitchat amont : octet pour octet ;
//   - poignée de main XX complète et transport dans les deux sens ;
//   - détection d'altération, rejeu, clés d'ordre faible.
//

import Foundation
import Testing
@testable import BitchatCore

private struct NoiseTestVector: Codable {
    let protocol_name: String
    let init_prologue: String
    let init_static: String
    let init_ephemeral: String
    let resp_static: String
    let resp_ephemeral: String
    let handshake_hash: String?
    let messages: [TestMessage]

    struct TestMessage: Codable {
        let payload: String
        let ciphertext: String
    }
}

private func hex(_ s: String) throws -> Data {
    guard let d = Data(hexString: s) else { throw NoiseTestFailure("hex invalide : \(s.prefix(16))…") }
    return d
}

private struct NoiseTestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

struct NoiseProtocolTests {

    private let keychain = MockKeychain()

    private func loadVectors() throws -> [NoiseTestVector] {
        guard let url = Bundle.module.url(forResource: "NoiseTestVectors", withExtension: "json") else {
            throw NoiseTestFailure("NoiseTestVectors.json absent du bundle de test")
        }
        return try JSONDecoder().decode([NoiseTestVector].self, from: Data(contentsOf: url))
    }

    // MARK: - Vecteurs officiels

    @Test func officialVectors() throws {
        let vectors = try loadVectors()
        #expect(vectors.count == 2)
        let protocolName = NoiseProtocolName(pattern: NoisePattern.XX.patternName).fullName
        for v in vectors {
            #expect(v.protocol_name == protocolName)
            try run(v)
        }
    }

    private func run(_ v: NoiseTestVector) throws {
        let prologue = try hex(v.init_prologue)
        let initiator = NoiseHandshakeState(
            role: .initiator, pattern: .XX, keychain: keychain,
            localStaticKey: try X25519PrivateKey(rawRepresentation: hex(v.init_static)),
            prologue: prologue,
            predeterminedEphemeralKey: try X25519PrivateKey(rawRepresentation: hex(v.init_ephemeral)))
        let responder = NoiseHandshakeState(
            role: .responder, pattern: .XX, keychain: keychain,
            localStaticKey: try X25519PrivateKey(rawRepresentation: hex(v.resp_static)),
            prologue: prologue,
            predeterminedEphemeralKey: try X25519PrivateKey(rawRepresentation: hex(v.resp_ephemeral)))

        // Trois messages de poignée de main : -> e ; <- e, ee, s, es ; -> s, se
        let order: [(NoiseHandshakeState, NoiseHandshakeState)] =
            [(initiator, responder), (responder, initiator), (initiator, responder)]
        for (i, (writer, reader)) in order.enumerated() {
            let payload = try hex(v.messages[i].payload)
            let expected = try hex(v.messages[i].ciphertext)
            let wire = try writer.writeMessage(payload: payload)
            #expect(wire == expected, "message \(i + 1) : \(wire.hexEncodedString()) ≠ \(expected.hexEncodedString())")
            #expect(try reader.readMessage(wire) == payload)
        }

        #expect(initiator.getHandshakeHash() == responder.getHandshakeHash())
        if let h = v.handshake_hash {
            #expect(initiator.getHandshakeHash() == (try hex(h)))
        }

        let (iSend, iRecv, _) = try initiator.getTransportCiphers(useExtractedNonce: false)
        let (rSend, rRecv, _) = try responder.getTransportCiphers(useExtractedNonce: false)

        // Transport : le répondeur envoie d'abord, puis alternance.
        for index in 3..<v.messages.count {
            let payload = try hex(v.messages[index].payload)
            let expected = try hex(v.messages[index].ciphertext)
            let (sender, receiver) = (index - 3) % 2 == 0 ? (rSend, iRecv) : (iSend, rRecv)
            let ct = try sender.encrypt(plaintext: payload)
            #expect(ct == expected, "transport \(index + 1) : \(ct.hexEncodedString()) ≠ \(expected.hexEncodedString())")
            #expect(try receiver.decrypt(ciphertext: ct) == payload)
        }
    }

    // MARK: - Poignée de main avec clés aléatoires

    private func handshake(extractedNonce: Bool) throws -> (aSend: NoiseCipherState, aRecv: NoiseCipherState,
                                                            bSend: NoiseCipherState, bRecv: NoiseCipherState,
                                                            aSawB: X25519PublicKey?, bSawA: X25519PublicKey?,
                                                            aKey: X25519PrivateKey, bKey: X25519PrivateKey) {
        let aKey = X25519PrivateKey(), bKey = X25519PrivateKey()
        let alice = NoiseHandshakeState(role: .initiator, pattern: .XX, keychain: keychain, localStaticKey: aKey)
        let bob = NoiseHandshakeState(role: .responder, pattern: .XX, keychain: keychain, localStaticKey: bKey)
        _ = try bob.readMessage(try alice.writeMessage())
        _ = try alice.readMessage(try bob.writeMessage())
        _ = try bob.readMessage(try alice.writeMessage())
        #expect(alice.isHandshakeComplete() && bob.isHandshakeComplete())
        let a = try alice.getTransportCiphers(useExtractedNonce: extractedNonce)
        let b = try bob.getTransportCiphers(useExtractedNonce: extractedNonce)
        return (a.send, a.receive, b.send, b.receive,
                alice.getRemoteStaticPublicKey(), bob.getRemoteStaticPublicKey(), aKey, bKey)
    }

    @Test func randomHandshakeAuthenticatesBothSides() throws {
        let s = try handshake(extractedNonce: true)
        #expect(s.aSawB == s.bKey.publicKey)
        #expect(s.bSawA == s.aKey.publicKey)

        let hello = Data("salut depuis un iPhone 5s".utf8)
        #expect(try s.bRecv.decrypt(ciphertext: try s.aSend.encrypt(plaintext: hello)) == hello)
        let reply = Data("bien reçu".utf8)
        #expect(try s.aRecv.decrypt(ciphertext: try s.bSend.encrypt(plaintext: reply)) == reply)
    }

    @Test func tamperedCiphertextIsRejected() throws {
        let s = try handshake(extractedNonce: true)
        var ct = try s.aSend.encrypt(plaintext: Data("message".utf8))
        ct[ct.count - 1] ^= 0x01
        #expect(throws: (any Error).self) { try s.bRecv.decrypt(ciphertext: ct) }
    }

    @Test func replayIsRejectedButReorderingIsAccepted() throws {
        let s = try handshake(extractedNonce: true)
        let m0 = try s.aSend.encrypt(plaintext: Data("0".utf8))
        let m1 = try s.aSend.encrypt(plaintext: Data("1".utf8))
        let m2 = try s.aSend.encrypt(plaintext: Data("2".utf8))
        // Arrivée dans le désordre (fréquent sur un mesh multi-sauts).
        #expect(try s.bRecv.decrypt(ciphertext: m2) == Data("2".utf8))
        #expect(try s.bRecv.decrypt(ciphertext: m0) == Data("0".utf8))
        #expect(try s.bRecv.decrypt(ciphertext: m1) == Data("1".utf8))
        // Rejeu.
        #expect(throws: (any Error).self) { try s.bRecv.decrypt(ciphertext: m1) }
    }

    @Test func lowOrderPublicKeysAreRejected() throws {
        let bad: [Data] = [
            Data(repeating: 0, count: 32),
            Data([0x01] + [UInt8](repeating: 0, count: 31)),
            Data([0xec] + [UInt8](repeating: 0xff, count: 30) + [0x7f]),
            Data(repeating: 0xff, count: 32),
        ]
        for key in bad {
            #expect(throws: (any Error).self) { try NoiseHandshakeState.validatePublicKey(key) }
        }
        #expect(throws: (any Error).self) { try NoiseHandshakeState.validatePublicKey(Data(repeating: 7, count: 31)) }
    }

    // MARK: - Primitives

    @Test func x25519MatchesRFC7748() throws {
        // RFC 7748 §6.1 (Alice / Bob)
        let a = try X25519PrivateKey(rawRepresentation: hex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
        let b = try X25519PrivateKey(rawRepresentation: hex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"))
        #expect(a.publicKey.rawRepresentation == (try hex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")))
        #expect(b.publicKey.rawRepresentation == (try hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")))
        let shared = try hex("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
        #expect(try a.sharedSecretFromKeyAgreement(with: b.publicKey) == shared)
        #expect(try b.sharedSecretFromKeyAgreement(with: a.publicKey) == shared)
    }

    @Test func chachaPolyRoundTripAndTagCheck() throws {
        // La conformité RFC 8439 octet pour octet est couverte par les vecteurs
        // Noise officiels ci-dessus (chaque message passe par ChaChaPoly).
        let key = CCRandom.bytes(32)
        let nonce = Data(repeating: 0, count: 4) + CCRandom.bytes(8)
        let ad = Data("en-tête".utf8)
        let plaintext = Data("Point de rendez-vous : la place, 18 h.".utf8)
        let sealed = try ChaChaPolyIETF.seal(plaintext, key: key, nonce: nonce, authenticating: ad)
        #expect(sealed.tag.count == 16 && sealed.ciphertext.count == plaintext.count)
        #expect(try ChaChaPolyIETF.open(ciphertext: sealed.ciphertext, tag: sealed.tag, key: key, nonce: nonce, authenticating: ad) == plaintext)
        #expect(throws: (any Error).self) {
            try ChaChaPolyIETF.open(ciphertext: sealed.ciphertext, tag: sealed.tag, key: key, nonce: nonce, authenticating: Data("autre".utf8))
        }
    }
}
