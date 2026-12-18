//
// NostrTests.swift
// BitchatCoreTests (RetroBitchat)
//
// Vecteurs générés indépendamment (Python : coincurve/libsecp256k1, cryptography,
// implémentation de référence NIP-44 d'après la spécification), pour vérifier
// le portage Swift contre autre chose que lui-même.
//

import Foundation
import Testing
@testable import BitchatCore

struct NostrTests {

    @Test func schnorrMatchesReference() throws {
        let key = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: Data(hexString: "6b911fd37cdf5c81d4c0adb1ab7fa822ed253ab0ad9aa18d77257c88b29b718e")!)
        #expect(key.xonlyPublicKey.hexEncodedString() == "385c3a6ec0b9d57a4330dbd6284989be5bd00e41c535f9ca39b6ae7c521b81cd")
        let sig = try key.sign(message: [UInt8](Data(hexString: "3785601d722c51d8dd14ae0c4b1503db7d101b59f5f5bfc9485427faf8b881a3")!),
                               auxiliaryRand: [UInt8](Data(hexString: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")!))
        #expect(sig.hexEncodedString() == "b3df5b5be35d485b4b418132699206c52a4969e1758e6ff3c10f2db77b64ba76b20b91e3f28c4c3d7cb864ad05bb196ffa731b66810217b356330b2538f7227d")
    }

    @Test func eventIdAndJSONMatchNIP01() throws {
        let content = "Eau potable au gymnase / route \"nord\" coupée\nhoraires:\t8h-12h é 🚰 \u{0B} fin"
        var event = NostrEvent(pubkey: "385c3a6ec0b9d57a4330dbd6284989be5bd00e41c535f9ca39b6ae7c521b81cd", createdAt: Date(timeIntervalSince1970: 1734550000),
                               kind: .ephemeralEvent, tags: [["g", "u09tv"], ["n", "anon1234"]], content: content)
        event = try event.withComputedEventId()
        #expect(event.id == "7cb5de7701cb7f9166f462b00d8676281e45db0d40d0de26b92801fdcc15c209")
        // Le JSON complet doit se relire à l'identique.
        let json = try event.jsonString()
        let back = try #require(NostrDirectMessages.parseEvent(json))
        #expect(back.content == content && back.id == event.id)
        #expect(!json.contains("\\/"))   // pas d'échappement des « / »
    }

    @Test func signedGeohashMessageVerifiesAndParses() throws {
        let key = try NostrKeyPair()
        let event = try GeohashChannel.makeMessage("eau au gymnase", geohash: "U09TV", nickname: "anon1234", key: key)
        #expect(event.isValidSignature())
        let msg = try #require(GeohashChannel.parse(event, ownPubkey: key.publicKeyHex))
        #expect(msg.geohash == "u09tv" && msg.nickname == "anon1234" && msg.isOwn)
        #expect(msg.displayName.hasSuffix("#" + String(key.publicKeyHex.suffix(4))))
        // Contenu altéré : rejeté.
        var forged = event
        forged = NostrEvent(pubkey: event.pubkey, createdAt: Date(), kind: .ephemeralEvent, tags: event.tags, content: "faux")
        #expect(GeohashChannel.parse(forged, ownPubkey: nil) == nil)
    }

    @Test func nip44MatchesReferenceImplementation() throws {
        let ck = try NIP44v2.conversationKey(privateKey: Data(hexString: "6b911fd37cdf5c81d4c0adb1ab7fa822ed253ab0ad9aa18d77257c88b29b718e")!,
                                             peerXOnlyPublicKey: Data(hexString: "952f546eba4169e82b818a2254884832ccae5642a18748dfbdb2982bacc6fd71")!)
        #expect(ck.hexEncodedString() == "3fb1bf18c49c4460e9efbb0b71e3f4788d3b8fe6d80c61cf4d53607b3f2e67e8")
        let payload = try NIP44v2.encrypt(plaintext: "message privé du canal #u09tv : rdv 18h", conversationKey: ck,
                                          nonce: Data(hexString: "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1")!)
        #expect(payload == "AqGhoaGhoaGhoaGhoaGhoaGhoaGhoaGhoaGhoaGhoaGhMgN9cjAiLnfhElTQvNISKloDJyKxLhDrp9VCPCn+vosBLSOWynRiBQ6FEe21DnUt+TL8YooKgEQ6npwlTxG4a2g6SVJqsgZnnG+9Wj89+0fD5cOzniJtVrM4ahbFs/KWl5o=")
        #expect(try NIP44v2.decrypt(payload: "AqGhoaGhoaGhoaGhoaGhoaGhoaGhoaGhoaGhoaGhoaGhMgN9cjAiLnfhElTQvNISKloDJyKxLhDrp9VCPCn+vosBLSOWynRiBQ6FEe21DnUt+TL8YooKgEQ6npwlTxG4a2g6SVJqsgZnnG+9Wj89+0fD5cOzniJtVrM4ahbFs/KWl5o=", conversationKey: ck) == "message privé du canal #u09tv : rdv 18h")
    }

    @Test func giftWrappedPrivateMessageRoundTrip() throws {
        let alice = try NostrKeyPair(), bob = try NostrKeyPair(), eve = try NostrKeyPair()
        let wrap = try NostrDirectMessages.wrap(content: "rdv 18h", messageID: "m-1", to: bob.publicKeyHex, from: alice)
        #expect(wrap.kind == 1059 && wrap.pubkey != alice.publicKeyHex)   // expéditeur masqué
        #expect(wrap.content.hasPrefix("v2:"))
        let opened = try #require(NostrDirectMessages.unwrap(wrap, with: bob))
        #expect(opened.content == "rdv 18h" && opened.messageID == "m-1")
        #expect(opened.senderPubkey == alice.publicKeyHex)
        #expect(NostrDirectMessages.unwrap(wrap, with: eve) == nil)
    }

    @Test func geohashEncodingAndRelaySelection() throws {
        #expect(Geohash.encode(latitude: 48.8566, longitude: 2.3522, precision: 5) == "u09tv")
        let c = Geohash.decodeCenter("u09tv")
        #expect(abs(c.lat - 48.86) < 0.05 && abs(c.lon - 2.35) < 0.05)
        let dir = GeoRelayDirectory(csv: """
        Relay URL,Latitude,Longitude
        relay.paris.example,48.85,2.35
        wss://relay.berlin.example/,52.52,13.40
        relay.nyc.example,40.71,-74.00
        relay.lyon.example,45.76,4.83
        """)
        #expect(dir.closestRelays(toGeohash: "u09tv", count: 2) == ["wss://relay.paris.example", "wss://relay.lyon.example"])
    }
}
