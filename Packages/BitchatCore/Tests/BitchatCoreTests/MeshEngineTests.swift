//
// MeshEngineTests.swift
// BitchatCoreTests (RetroBitchat)
//
// Réseau simulé, sans Bluetooth : des nœuds MeshEngine reliés par des liens
// qui n'acceptent que `linkLimit` octets par trame (182 ≈ MTU d'un iPhone 5s),
// ce qui force la fragmentation.
//

import Foundation
import Testing
@testable import BitchatCore

private final class SimNetwork {
    final class Node: MeshEngineDelegate {
        let name: String
        let engine: MeshEngine
        weak var network: SimNetwork?
        var events: [MeshEvent] = []

        init(_ name: String) {
            self.name = name
            self.engine = MeshEngine(identity: MeshIdentity(nickname: name))
            engine.delegate = self
        }

        func meshEngine(_ engine: MeshEngine, broadcast packet: BitchatPacket,
                        excluding link: MeshLinkID?, delayMs: Int) {
            network?.transmit(from: self, packet: packet, excluding: link)
        }

        func meshEngine(_ engine: MeshEngine, didProduce event: MeshEvent) {
            events.append(event)
        }

        func meshEngine(_ engine: MeshEngine, send packet: BitchatPacket, to link: MeshLinkID) {
            network?.transmit(from: self, packet: packet, only: link)
        }

        var messages: [MeshPublicMessage] {
            events.compactMap { if case .publicMessage(let m) = $0 { return m } else { return nil } }
        }
    }

    let linkLimit: Int
    var nodes: [String: Node] = [:]
    var links: Set<String> = []
    private var queue: [(to: Node, data: Data, link: String)] = []
    private(set) var framesSent = 0
    private(set) var maxFrameSize = 0

    init(linkLimit: Int) { self.linkLimit = linkLimit }

    @discardableResult
    func add(_ name: String) -> Node {
        let node = Node(name)
        node.network = self
        nodes[name] = node
        return node
    }

    func connect(_ a: String, _ b: String) {
        links.insert([a, b].sorted().joined(separator: "|"))
        for n in [a, b] { nodes[n]?.engine.directLinkCount = neighbours(of: n).count }
    }

    func neighbours(of name: String) -> [String] {
        links.compactMap { link in
            let parts = link.split(separator: "|").map(String.init)
            if parts[0] == name { return parts[1] }
            if parts[1] == name { return parts[0] }
            return nil
        }
    }

    func transmit(from node: Node, packet: BitchatPacket, excluding: MeshLinkID?) {
        let frames = MeshFraming.frames(for: packet, linkLimit: linkLimit)
        for neighbour in neighbours(of: node.name) where neighbour != excluding {
            guard let target = nodes[neighbour] else { continue }
            for f in frames {
                framesSent += 1
                maxFrameSize = max(maxFrameSize, f.count)
                queue.append((target, f, node.name))
            }
        }
    }

    func transmit(from node: Node, packet: BitchatPacket, only link: MeshLinkID) {
        guard neighbours(of: node.name).contains(link), let target = nodes[link] else { return }
        for f in MeshFraming.frames(for: packet, linkLimit: linkLimit) {
            framesSent += 1
            queue.append((target, f, node.name))
        }
    }

    /// Livre toutes les trames en attente (y compris celles produites par les relais).
    func run() {
        var guardCount = 0
        while !queue.isEmpty && guardCount < 100_000 {
            let item = queue.removeFirst()
            item.to.engine.receive(item.data, from: item.link)
            guardCount += 1
        }
    }
}

struct MeshEngineTests {

    @Test func announceThenPublicMessageAcrossDirectLink() throws {
        let net = SimNetwork(linkLimit: 512)
        let a = net.add("alice"), b = net.add("bob")
        net.connect("alice", "bob")

        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        #expect(a.engine.knownPeers.map(\.nickname) == ["bob"])
        #expect(b.engine.knownPeers.map(\.nickname) == ["alice"])
        #expect(b.engine.knownPeers.first?.peerID == a.engine.identity.peerID)

        let sent = try #require(a.engine.sendPublicMessage("  bonjour le mesh  "))
        #expect(sent.text == "bonjour le mesh" && sent.isOwn)
        net.run()
        #expect(b.messages.map(\.text) == ["bonjour le mesh"])
        #expect(b.messages.first?.senderNickname == "alice")
        #expect(a.messages.isEmpty)  // pas d'écho de son propre message
    }

    @Test func relayCarriesMessagesOverMultipleHopsWithSmallMTU() throws {
        // A — B — C : A et C ne se voient pas directement ; liens de 182 octets.
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B"), c = net.add("C")
        net.connect("A", "B"); net.connect("B", "C")

        for n in [a, b, c] { n.engine.sendAnnounce() }
        net.run()
        #expect(Set(c.engine.knownPeers.map(\.nickname)) == ["A", "B"])
        #expect(Set(a.engine.knownPeers.map(\.nickname)) == ["B", "C"])

        let long = String(repeating: "Point de rendez-vous : gymnase municipal. ", count: 20)
        _ = try #require(a.engine.sendPublicMessage(long))
        net.run()

        #expect(c.messages.count == 1)                       // reçu une seule fois (déduplication)
        #expect(c.messages.first?.text == long.trimmingCharacters(in: .whitespaces))
        #expect(c.messages.first?.senderNickname == "A")
        #expect(b.messages.count == 1)
        #expect(net.maxFrameSize <= 182)                     // tout a été fragmenté à la bonne taille
    }

    @Test func messageFromUnknownPeerIsIgnored() throws {
        let net = SimNetwork(linkLimit: 512)
        let a = net.add("alice"), b = net.add("bob")
        net.connect("alice", "bob")
        // Pas d'announce : bob ne connaît pas alice, donc ne peut pas vérifier la signature.
        _ = a.engine.sendPublicMessage("qui suis-je ?")
        net.run()
        #expect(b.messages.isEmpty)
    }

    @Test func forgedSignatureIsRejected() throws {
        let alice = MeshEngine(identity: MeshIdentity(nickname: "alice"))
        let bobNode = SimNetwork.Node("bob")
        let mallory = MeshIdentity(nickname: "mallory")

        // Bob apprend l'announce authentique d'alice.
        let collector = Collector()
        alice.delegate = collector
        alice.sendAnnounce()
        for p in collector.packets { bobNode.engine.receive(try #require(p.toBinaryData()), from: "l") }
        #expect(bobNode.engine.knownPeers.count == 1)

        // Mallory forge un message « d'alice » signé avec sa propre clé.
        var forged = BitchatPacket(type: MessageType.message.rawValue,
                                   senderID: alice.identity.peerIDData, recipientID: nil,
                                   timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
                                   payload: Data("faux".utf8), signature: nil, ttl: 7)
        forged = try #require(mallory.sign(forged))
        bobNode.engine.receive(try #require(forged.toBinaryData()), from: "l")
        #expect(bobNode.messages.isEmpty)
    }

    @Test func announceWithMismatchedPeerIDIsRejected() throws {
        let real = MeshIdentity(nickname: "real")
        let other = MeshIdentity(nickname: "other")
        let payload = try #require(AnnouncementPacket(nickname: "imposteur", noisePublicKey: other.noisePublicKey,
                                                      signingPublicKey: real.signingPublicKey,
                                                      directNeighbors: nil).encode())
        let packet = try #require(real.sign(BitchatPacket(type: MessageType.announce.rawValue,
                                                         senderID: real.peerIDData, recipientID: nil,
                                                         timestamp: 1, payload: payload,
                                                         signature: nil, ttl: 7)))
        let node = SimNetwork.Node("bob")
        node.engine.receive(try #require(packet.toBinaryData()), from: "l")
        #expect(node.engine.knownPeers.isEmpty)
    }

    @Test func leaveRemovesPeer() throws {
        let net = SimNetwork(linkLimit: 512)
        let a = net.add("alice"), b = net.add("bob")
        net.connect("alice", "bob")
        a.engine.sendAnnounce(); net.run()
        #expect(b.engine.knownPeers.count == 1)
        a.engine.sendLeave(); net.run()
        #expect(b.engine.knownPeers.isEmpty)
        #expect(b.events.contains(.peerLeft(a.engine.identity.peerID)))
    }

    @Test func privateMessageAcrossRelayWithHandshakeAndAck() throws {
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B"), c = net.add("C")
        net.connect("A", "B"); net.connect("B", "C")
        for n in [a, b, c] { n.engine.sendAnnounce() }
        net.run()

        let cID = c.engine.identity.peerID
        let sent = try #require(a.engine.sendPrivateMessage("rdv 18h à la mairie", to: cID))
        #expect(sent.state == .sending)      // pas encore de session
        net.run()                             // poignée de main (3 messages) puis envoi, via B

        let received = c.events.compactMap { e -> MeshPrivateMessage? in
            if case .privateMessage(let m) = e { return m } else { return nil } }
        #expect(received.map(\.text) == ["rdv 18h à la mairie"])
        #expect(received.first?.peerNickname == "A")
        #expect(received.first?.id == sent.id)

        // A reçoit l'accusé « délivré ».
        #expect(a.events.contains(.deliveryUpdate(messageID: sent.id, peerID: cID, state: .delivered)))
        // B a relayé sans rien pouvoir lire.
        #expect(!b.events.contains { if case .privateMessage = $0 { return true } else { return false } })

        // Session établie : le deuxième message part tout de suite.
        let second = try #require(a.engine.sendPrivateMessage("bien reçu ?", to: cID))
        #expect(second.state == .sent)
        net.run()
        #expect(c.events.filter { if case .privateMessage = $0 { return true } else { return false } }.count == 2)

        // Réponse dans l'autre sens, sur la même session.
        _ = c.engine.sendPrivateMessage("oui", to: a.engine.identity.peerID)
        net.run()
        #expect(a.events.contains { if case .privateMessage(let m) = $0 { return m.text == "oui" } else { return false } })
    }

    @Test func authenticatedPeerStateIsExchangedWithoutLooping() throws {
        let net = SimNetwork(linkLimit: 512)
        let a = net.add("A"), b = net.add("B")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        _ = a.engine.sendPrivateMessage("salut", to: b.engine.identity.peerID)
        let before = net.framesSent
        net.run()   // poignée de main, message, états authentifiés, échos : doit s'arrêter
        #expect(net.framesSent - before < 60)
        #expect(a.engine.sessions[b.engine.identity.peerID.id]?.peerStateVerified == true)
        #expect(b.engine.sessions[a.engine.identity.peerID.id]?.peerStateVerified == true)
        // L'annonce porte la capacité « médias privés ».
        let collector = Collector()
        a.engine.delegate = collector
        a.engine.sendAnnounce()
        let first = try #require(collector.packets.first)
        let announce = try #require(AnnouncementPacket.decode(from: first.payload))
        #expect(announce.capabilities?.contains(.privateMedia) == true)
    }

    @Test func simultaneousHandshakesConverge() throws {
        let net = SimNetwork(linkLimit: 512)
        let a = net.add("A"), b = net.add("B")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        // Les deux écrivent en même temps, avant toute session.
        _ = a.engine.sendPrivateMessage("salut B", to: b.engine.identity.peerID)
        _ = b.engine.sendPrivateMessage("salut A", to: a.engine.identity.peerID)
        net.run()
        // Le perdant du départage relance dès que sa poignée expire ; on simule le temps qui passe.
        let later = Date().addingTimeInterval(NoisePeerSession.handshakeTimeout + 1)
        a.engine.retryStalledHandshakes(now: later); b.engine.retryStalledHandshakes(now: later)
        net.run()
        let toB = b.events.compactMap { e -> String? in if case .privateMessage(let m) = e { return m.text } else { return nil } }
        let toA = a.events.compactMap { e -> String? in if case .privateMessage(let m) = e { return m.text } else { return nil } }
        #expect(toB.contains("salut B"))
        #expect(toA.contains("salut A"))
    }

    @Test func latecomerCatchesUpThroughSync() throws {
        // A et B discutent ; C arrive plus tard, à portée de B seulement.
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B"), c = net.add("C")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        _ = a.engine.sendPublicMessage("eau potable au gymnase")
        _ = b.engine.sendPublicMessage("route nord coupée")
        net.run()
        #expect(c.messages.isEmpty)

        net.connect("B", "C")
        c.engine.requestSyncNow()   // C envoie son filtre (vide) à B
        net.run()

        #expect(Set(c.messages.map(\.text)) == ["eau potable au gymnase", "route nord coupée"])
        #expect(Set(c.engine.knownPeers.map(\.nickname)) == ["A", "B"])

        // Deuxième demande : C a tout, B ne renvoie rien de neuf.
        let before = c.messages.count
        c.engine.requestSyncNow(now: Date().addingTimeInterval(1))
        net.run()
        #expect(c.messages.count == before)
    }

    @Test func syncFilterRoundTripsThroughWireFormat() throws {
        let node = SimNetwork.Node("x")
        for i in 0..<50 { _ = node.engine.sendPublicMessage("message \(i)") }
        let request = node.engine.buildSyncRequest(types: .publicMessages, now: Date())
        let decoded = try #require(RequestSyncPacket.decode(from: request.encode()))
        let sorted = GCSFilter.decodeToSortedSet(p: decoded.p, m: decoded.m, data: decoded.data)
        let fastMod = GCSFilter.FastMod(modulo: decoded.m)
        // Tout ce qu'on a doit être « présent » dans notre propre filtre.
        for entry in node.engine.syncStore.entries(for: .publicMessages, now: Date()) {
            #expect(GCSFilter.contains(sortedValues: sorted, candidate: fastMod.bucket(forHash64: entry.hash64)))
        }
    }

    @Test func courierCarriesMessageToPeerWhoWasAway() throws {
        // A, B, C se croisent ; C part. A écrit à C, B porte le message, puis recroise C.
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B"), c = net.add("C")
        net.connect("A", "B"); net.connect("B", "C")
        for n in [a, b, c] { n.engine.sendAnnounce() }
        net.run()

        net.links.remove("B|C")                                    // C s'éloigne
        let later = Date().addingTimeInterval(NoisePeerSession.handshakeTimeout + 1)
        a.engine.expirePeers(silentFor: 0, now: later)              // A ne voit plus personne…
        b.engine.sendAnnounce(); net.run()                           // …sauf B qui est toujours là

        let cID = c.engine.identity.peerID
        let sent = try #require(a.engine.sendPrivateMessage("on se retrouve au refuge", to: cID))
        net.run()                                                    // poignée de main sans réponse
        a.engine.retryStalledHandshakes(now: later.addingTimeInterval(NoisePeerSession.handshakeTimeout + 1))
        net.run()
        #expect(a.events.contains(.deliveryUpdate(messageID: sent.id, peerID: cID, state: .carried)))
        #expect(b.engine.carriedMailCount == 1)
        // B ne peut pas lire ce qu'il porte.
        #expect(!b.events.contains { if case .privateMessage = $0 { return true } else { return false } })

        net.connect("B", "C")                                        // C revient près de B
        c.engine.sendAnnounce(); net.run()
        let got = c.events.compactMap { e -> MeshPrivateMessage? in if case .privateMessage(let m) = e { return m } else { return nil } }
        #expect(got.map(\.text) == ["on se retrouve au refuge"])
        #expect(got.first?.peerID == a.engine.identity.peerID)
        #expect(b.engine.carriedMailCount == 0)
    }

    @Test func filesTravelPubliclyAndPrivatelyAcrossRelay() throws {
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B"), c = net.add("C")
        net.connect("A", "B"); net.connect("B", "C")
        for n in [a, b, c] { n.engine.sendAnnounce() }
        net.run()

        func files(_ n: SimNetwork.Node) -> [MeshFile] {
            n.events.compactMap { if case .file(let f) = $0 { return f } else { return nil } }
        }

        // Photo publique (données aléatoires : incompressibles, ~20 Ko → >100 fragments).
        let photo = CCRandom.bytes(20_000)
        _ = try #require(a.engine.sendPublicFile(photo, fileName: "../../photo.jpg", mimeType: "image/jpeg"))
        net.run()
        let gotC = try #require(files(c).first)
        #expect(gotC.content == photo && gotC.isImage && gotC.privatePeer == nil)
        #expect(gotC.fileName == "photo.jpg")            // chemin neutralisé
        #expect(gotC.senderNickname == "A")
        #expect(files(b).count == 1)

        // Vocal privé de A vers C : seul C le reçoit.
        let voice = CCRandom.bytes(70_000)              // > 64 Ko : paquet chiffré en v2
        _ = a.engine.sendPrivateFile(voice, fileName: "vocal.m4a", mimeType: "audio/mp4",
                                     to: c.engine.identity.peerID)
        net.run()
        let privateFiles = files(c).filter { $0.privatePeer != nil }
        #expect(privateFiles.count == 1)
        #expect(privateFiles.first?.content == voice && privateFiles.first?.isAudio == true)
        #expect(files(b).count == 1)                     // B n'a vu que la photo publique
    }

    @Test func latecomerCatchesUpOnFiles() throws {
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B"), c = net.add("C")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        let photo = CCRandom.bytes(5_000)
        _ = a.engine.sendPublicFile(photo, fileName: "plan.jpg", mimeType: "image/jpeg")
        net.run()

        net.connect("B", "C")
        c.engine.requestSyncNow()        // annonces et messages d'abord
        c.engine.requestFileSyncNow()    // puis les fichiers
        net.run()
        let got = c.events.compactMap { e -> MeshFile? in if case .file(let f) = e { return f } else { return nil } }
        #expect(got.map(\.content) == [photo])
        #expect(got.first?.senderNickname == "A")
    }

    @Test func slowFragmentsStillReassemble() throws {
        // Une photo qui met 3 min à passer : un fragment toutes les 20 s.
        let id = MeshIdentity(nickname: "x")
        let packet = try #require(id.sign(BitchatPacket(type: MessageType.fileTransfer.rawValue,
                                                       senderID: id.peerIDData, recipientID: nil, timestamp: 1,
                                                       payload: CCRandom.bytes(900), signature: nil, ttl: 7)))
        let whole = try #require(packet.toBinaryData(padding: false))
        let fragments = MeshFraming.fragmentPackets(for: packet, encoded: whole, chunkSize: 100)
        let assembler = FragmentAssembler()
        var t = Date()
        var result: Data?
        for f in fragments {
            result = assembler.add(f, now: t) ?? result
            t = t.addingTimeInterval(20)
        }
        #expect(result == whole)
        // Mais un assemblage abandonné (plus de 30 s sans fragment) est purgé.
        let other = MeshFraming.fragmentPackets(for: packet, encoded: whole, chunkSize: 100)
        _ = assembler.add(other[0], now: t)
        _ = assembler.add(other[1], now: t.addingTimeInterval(31))
        #expect(assembler.add(other[2], now: t.addingTimeInterval(31)) == nil)
    }

    @Test func signedDirectFileFromKnownPeerIsDeliveredPrivately() throws {
        let net = SimNetwork(linkLimit: 512)
        let a = net.add("A"), b = net.add("B")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        let body = try #require(BitchatFilePacket(fileName: "p.jpg", fileSize: 3, mimeType: "image/jpeg",
                                                 content: Data([1, 2, 3])).encode())
        let packet = try #require(a.engine.identity.sign(BitchatPacket(
            type: MessageType.fileTransfer.rawValue, senderID: a.engine.identity.peerIDData,
            recipientID: b.engine.identity.peerIDData, timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: body, signature: nil, ttl: 7)))
        b.engine.receive(try #require(packet.toBinaryData()), from: "A")
        let got = b.events.compactMap { e -> MeshFile? in if case .file(let f) = e { return f } else { return nil } }
        #expect(got.count == 1 && got.first?.privatePeer == a.engine.identity.peerID && got.first?.isImage == true)
    }

    @Test func privatePhotoIsAcknowledgedWithStableID() throws {
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        let name = "img_\(UUID().uuidString).jpg"
        let sent = try #require(a.engine.sendPrivateFile(CCRandom.bytes(3000), fileName: name, mimeType: "image/jpeg",
                                                          to: b.engine.identity.peerID))
        #expect(sent.id.hasPrefix("media-") && sent.id.count == 38)
        net.run()
        let got = b.events.compactMap { e -> MeshFile? in if case .file(let f) = e { return f } else { return nil } }
        #expect(got.first?.id == sent.id)
        #expect(a.events.contains(.deliveryUpdate(messageID: sent.id, peerID: b.engine.identity.peerID, state: .delivered)))
        // Nom non conforme : pas d'identifiant stable (comme bitchat).
        #expect(PrivateMediaMessageIdentity.stableID(senderPeerID: a.engine.identity.peerID,
                                                     recipientPeerID: b.engine.identity.peerID,
                                                     fileName: "photo.jpg") == nil)
    }

    @Test func handshakeMessagesFitInOneFrameOnNarrowLink() throws {
        // Bourrés, ils feraient 256 o : deux fragments sur un lien de 182 o,
        // et l'officiel ne rattacherait pas la session au lien.
        let a = MeshIdentity(nickname: "a"), b = MeshIdentity(nickname: "b")
        let (initiator, m1) = try NoisePeerSession.initiate(localStatic: a.noiseKey, now: Date())
        let (_, m2) = try NoisePeerSession.respond(to: m1, localStatic: b.noiseKey, now: Date())
        let m3 = try #require(try initiator.continueHandshake(with: m2))
        for message in [m1, m2, m3] {
            let packet = BitchatPacket(type: MessageType.noiseHandshake.rawValue, senderID: a.peerIDData,
                                       recipientID: b.peerIDData, timestamp: 1, payload: message,
                                       signature: nil, ttl: 7)
            let frames = MeshFraming.frames(for: packet, linkLimit: 182)
            #expect(frames.count == 1)
            #expect(BinaryProtocol.decode(try #require(frames.first))?.payload == message)
            // Lien large : toujours bourré, comme l'officiel.
            #expect(MeshFraming.frames(for: packet, linkLimit: 512).first?.count == 256)
        }
    }

    @Test func framesNeverExceed512BytesEvenOnA514ByteLink() throws {
        // iPhone SE ↔ officiel : iOS annonce 514 o, la spécification BLE en permet 512.
        let id = MeshIdentity(nickname: "a")
        let packet = BitchatPacket(type: MessageType.noiseEncrypted.rawValue, senderID: id.peerIDData,
                                   recipientID: Data(repeating: 7, count: 8), timestamp: 1,
                                   payload: CCRandom.bytes(30_000), signature: nil, ttl: 7)
        let frames = MeshFraming.frames(for: packet, linkLimit: 514)
        #expect(frames.count > 1)
        #expect(frames.allSatisfy { $0.count <= 512 })
    }

    @Test func handshakeRetriesBackOff() throws {
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        net.links.removeAll()                       // B n'entend plus rien
        let bID = b.engine.identity.peerID, key = bID.id
        let t0 = Date()
        _ = a.engine.sendPrivateMessage("allô", to: bID, now: t0)
        #expect(a.engine.handshakeAttempts[key]?.count == 1)
        // L'officiel s'annonce toutes les 4 s : pas de relance à chaque annonce.
        a.engine.resumeHandshakeIfWaiting(for: bID, now: t0.addingTimeInterval(4))
        #expect(a.engine.handshakeAttempts[key]?.count == 1)
        a.engine.resumeHandshakeIfWaiting(for: bID, now: t0.addingTimeInterval(8))
        #expect(a.engine.handshakeAttempts[key]?.count == 2)
        a.engine.resumeHandshakeIfWaiting(for: bID, now: t0.addingTimeInterval(20))   // 12 s < 16 s
        #expect(a.engine.handshakeAttempts[key]?.count == 2)
        a.engine.resumeHandshakeIfWaiting(for: bID, now: t0.addingTimeInterval(24))
        #expect(a.engine.handshakeAttempts[key]?.count == 3)
        // Au plus 4 essais par minute, même avec une annonce chaque seconde.
        for s in 25...68 { a.engine.resumeHandshakeIfWaiting(for: bID, now: t0.addingTimeInterval(TimeInterval(s))) }
        #expect((a.engine.handshakeAttempts[key]?.count ?? 0) <= 4)
        // B revient : la poignée de main aboutit et le compteur repart de zéro.
        net.connect("A", "B")
        a.engine.resumeHandshakeIfWaiting(for: bID, now: t0.addingTimeInterval(200))
        net.run()
        #expect(a.engine.hasEstablishedSession(with: bID))
        #expect(a.engine.handshakeAttempts[key] == nil)
        #expect(b.events.contains { if case .privateMessage(let m) = $0 { return m.text == "allô" } else { return false } })
    }

    @Test func unacknowledgedPrivateFileIsResentAfterSessionRenewal() throws {
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        let aID = a.engine.identity.peerID, bID = b.engine.identity.peerID
        _ = a.engine.sendPrivateMessage("salut", to: bID); net.run()
        #expect(a.engine.hasEstablishedSession(with: bID))

        // La photo part pendant que le lien tombe : perdue.
        net.links.removeAll()
        let name = "img_\(UUID().uuidString).jpg"
        let photo = CCRandom.bytes(4_000)
        let sent = try #require(a.engine.sendPrivateFile(photo, fileName: name, mimeType: "image/jpeg", to: bID))
        net.run()
        #expect(a.engine.unackedPrivate[bID.id]?.map(\.id) == [sent.id])

        // Comme l'officiel à la reconnexion : B jette sa session et en renégocie une.
        b.engine.sessions.removeAll()
        net.connect("A", "B")
        _ = b.engine.sendPrivateMessage("tu m'entends ?", to: aID); net.run()

        let got = b.events.compactMap { e -> MeshFile? in if case .file(let f) = e { return f } else { return nil } }
        #expect(got.map(\.id) == [sent.id])
        #expect(got.first?.content == photo)
        #expect(a.events.contains(.deliveryUpdate(messageID: sent.id, peerID: bID, state: .delivered)))
        #expect(a.engine.unackedPrivate[bID.id] == nil)   // accusé : plus rien à renvoyer
    }

    @Test func unacknowledgedPrivateFileIsResentAfterSilence() throws {
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        let bID = b.engine.identity.peerID
        _ = a.engine.sendPrivateMessage("salut", to: bID); net.run()

        // Le vocal part, mais la fin du train se perd (lien fermé juste après) ; même session.
        net.links.removeAll()
        let voice = CCRandom.bytes(6_000)
        let sent = try #require(a.engine.sendPrivateFile(voice, fileName: "voice_\(UUID().uuidString).m4a",
                                                         mimeType: "audio/mp4", to: bID))
        net.run()
        net.connect("A", "B")
        let start = Date()
        a.engine.retryStalledHandshakes(now: start.addingTimeInterval(10)); net.run()
        #expect(a.engine.unackedPrivate[bID.id]?.first?.sends == 1)        // trop tôt : pas de renvoi
        a.engine.retryStalledHandshakes(now: start.addingTimeInterval(60)); net.run()

        let got = b.events.compactMap { e -> MeshFile? in if case .file(let f) = e { return f } else { return nil } }
        #expect(got.map(\.id) == [sent.id])
        #expect(got.first?.content == voice)
        #expect(a.engine.unackedPrivate[bID.id] == nil)
    }

    @Test func unknownUUIDAckAcknowledgesOldestPendingFile() throws {
        let net = SimNetwork(linkLimit: 512)
        let a = net.add("A"), b = net.add("B")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        let aID = a.engine.identity.peerID, bID = b.engine.identity.peerID
        _ = a.engine.sendPrivateMessage("salut", to: bID); net.run()

        net.links.removeAll()
        _ = try #require(a.engine.sendPrivateFile(CCRandom.bytes(3_000), fileName: "img_\(UUID().uuidString).jpg",
                                                  mimeType: "image/jpeg", to: bID))
        net.run()
        #expect(a.engine.unackedPrivate[bID.id]?.count == 1)
        net.connect("A", "B")
        // Comme l'officiel de l'App Store : accusé avec un UUID à lui.
        let ack = NoisePayload(type: .delivered, data: Data(UUID().uuidString.utf8)).encode()
        _ = b.engine.deliverPrivatePayload(ack, messageID: nil, to: aID, now: Date()); net.run()
        #expect(a.engine.unackedPrivate[bID.id] == nil)
    }

    @Test func encryptedPacketWithoutSessionTriggersHandshake() throws {
        let net = SimNetwork(linkLimit: 182)
        let a = net.add("A"), b = net.add("B")
        net.connect("A", "B")
        a.engine.sendAnnounce(); b.engine.sendAnnounce(); net.run()
        let aID = a.engine.identity.peerID, bID = b.engine.identity.peerID
        _ = a.engine.sendPrivateMessage("salut", to: bID); net.run()
        #expect(b.engine.hasEstablishedSession(with: aID))

        // iOS a relancé A : sessions perdues. B écrit avec l'ancienne.
        a.engine.sessions.removeAll()
        let msg = try #require(b.engine.sendPrivateMessage("toujours là ?", to: aID))
        #expect(msg.state == .sent)
        net.run()
        // A a relancé le chiffrement ; B a renvoyé son message dans la nouvelle session.
        #expect(a.engine.hasEstablishedSession(with: bID))
        let texts = a.events.compactMap { e -> String? in if case .privateMessage(let m) = e { return m.text } else { return nil } }
        #expect(texts.contains("toujours là ?"))
        #expect(b.events.contains(.deliveryUpdate(messageID: msg.id, peerID: aID, state: .delivered)))
    }

    @Test func ed25519MatchesRFC8032() throws {
        // RFC 8032 §7.1, test 1 (message vide)
        let key = try Ed25519PrivateKey(rawRepresentation: Data(hexString: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")!)
        #expect(key.publicKey.rawRepresentation == Data(hexString: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")!)
        let sig = key.signature(for: Data())
        #expect(sig == Data(hexString: "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")!)
        #expect(key.publicKey.isValidSignature(sig, for: Data()))
        #expect(!key.publicKey.isValidSignature(sig, for: Data([0])))
    }

    @Test func fragmentsReassembleInAnyOrder() throws {
        let id = MeshIdentity(nickname: "x")
        let packet = try #require(id.sign(BitchatPacket(type: MessageType.message.rawValue,
                                                       senderID: id.peerIDData, recipientID: nil,
                                                       timestamp: 42, payload: CCRandom.bytes(1500),  // aléatoire : pas compressible
                                                       signature: nil, ttl: 7)))
        let whole = try #require(packet.toBinaryData(padding: true))
        let fragments = MeshFraming.fragmentPackets(for: packet, encoded: whole, chunkSize: 100)
        #expect(fragments.count > 3)
        let assembler = FragmentAssembler()
        var result: Data?
        for f in fragments.reversed() { result = assembler.add(f) ?? result }
        #expect(result == whole)
        #expect(assembler.pendingCount == 0)
    }
}

private final class Collector: MeshEngineDelegate {
    var packets: [BitchatPacket] = []
    func meshEngine(_ engine: MeshEngine, broadcast packet: BitchatPacket, excluding link: MeshLinkID?, delayMs: Int) {
        packets.append(packet)
    }
    func meshEngine(_ engine: MeshEngine, didProduce event: MeshEvent) {}
    func meshEngine(_ engine: MeshEngine, send packet: BitchatPacket, to link: MeshLinkID) {}
}
