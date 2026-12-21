//
// RetroInteropTests.swift
// Copié par la CI de RetroBitchat dans bitchatTests/ du dépôt officiel
// (permissionlesstech/bitchat), avec BitchatCore ajouté comme dépendance.
//
// But : faire passer de vrais envois RetroBitchat (MeshEngine + MeshFraming)
// dans la vraie chaîne de réception de l'officiel (ingress, fragments, Noise,
// validation, stockage, livraison), puis imprimer son journal interne
// (SecureLogger) pour voir exactement où un fichier est rejeté.
//

import AVFoundation
import BitFoundation
import BitLogger
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import bitchat
import BitchatCore

@Suite("RetroBitchat → officiel", .serialized)
struct RetroInteropTests {

    // MARK: Côté RetroBitchat

    final class RetroSide: BitchatCore.MeshEngineDelegate {
        private(set) var outbound: [BitchatCore.BitchatPacket] = []
        private(set) var events: [BitchatCore.MeshEvent] = []
        func meshEngine(_ engine: BitchatCore.MeshEngine, broadcast packet: BitchatCore.BitchatPacket,
                        excluding link: BitchatCore.MeshLinkID?, delayMs: Int) { outbound.append(packet) }
        func meshEngine(_ engine: BitchatCore.MeshEngine, didProduce event: BitchatCore.MeshEvent) { events.append(event) }
        func meshEngine(_ engine: BitchatCore.MeshEngine, send packet: BitchatCore.BitchatPacket,
                        to link: BitchatCore.MeshLinkID) { outbound.append(packet) }
        func drain() -> [BitchatCore.BitchatPacket] { defer { outbound.removeAll() }; return outbound }
    }

    final class PacketBox: @unchecked Sendable {
        private let lock = NSLock()
        private var packets: [BitFoundation.BitchatPacket] = []
        func record(_ p: BitFoundation.BitchatPacket) { lock.lock(); packets.append(p); lock.unlock() }
        func drain() -> [BitFoundation.BitchatPacket] {
            lock.lock(); defer { packets.removeAll(); lock.unlock() }; return packets
        }
    }

    final class Capture: TransportEventDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [BitFoundation.BitchatMessage] = []
        @MainActor func didReceiveTransportEvent(_ event: TransportEvent) {
            guard case .messageReceived(let message) = event else { return }
            lock.lock(); messages.append(message); lock.unlock()
        }
        func snapshot() -> [BitFoundation.BitchatMessage] { lock.lock(); defer { lock.unlock() }; return messages }
    }

    // MARK: Banc

    /// Sur le téléphone, l'officiel est central et RetroBitchat lui envoie des
    /// notifications : l'officiel les reçoit sur un lien `.peripheral(uuid)`.
    static let retroLink: BLEIngressLinkID = .peripheral(UUID().uuidString)

    struct Bench {
        let official: BLEService
        let capture: Capture
        let officialOut: PacketBox
        let retro: BitchatCore.MeshEngine
        let retroSide: RetroSide
        let linkLimit: Int
        var ingested = 0
        /// Comme sur le téléphone : l'officiel est central et reçoit nos
        /// notifications à travers cet assembleur de flux.
        var assembler = NotificationStreamAssembler()
        /// Rythme du téléphone : nombre de trames par tranche de 330 ms
        /// (journal du 21/12 : 53 morceaux en ~17 s). 0 = tout d'un coup.
        var framesPerTick = 0

        /// L'officiel tel que RetroBitchat le connaît (par son annonce).
        var officialID: BitchatCore.PeerID? {
            retro.knownPeers.first { $0.peerID.id == official.myPeerID.id }?.peerID
        }

        /// Échange les paquets dans les deux sens jusqu'au calme.
        mutating func pump(rounds: Int = 60) async {
            for _ in 0..<rounds {
                var moved = false
                for packet in retroSide.drain() {
                    moved = true
                    for notification in BitchatCore.MeshFraming.frames(for: packet, linkLimit: linkLimit) {
                        let result = assembler.append(notification)
                        if result.reset || !result.droppedPrefixes.isEmpty {
                            print("‼️ assembleur de l'officiel : reset=\(result.reset) octets jetés=\(result.droppedPrefixes.count) (type \(packet.type))")
                        }
                        for frame in result.frames {
                            guard let decoded = BitFoundation.BinaryProtocol.decode(frame) else {
                                print("‼️ l'officiel ne sait pas décoder une trame RetroBitchat (\(frame.count) o, type \(packet.type))")
                                continue
                            }
                            ingested += 1
                            official._test_ingestFrame(decoded, link: RetroInteropTests.retroLink)
                            if framesPerTick > 0, ingested % framesPerTick == 0 {
                                // Pendant ce temps l'officiel vit : minuteries, annonces, sync.
                                try? await Task.sleep(nanoseconds: 330_000_000)
                                official._test_fenceEngine()
                                for reply in officialOut.drain() {
                                    if let data = reply.toBinaryData(padding: false) { retro.receive(data, from: "p-OFFICIAL") }
                                }
                            }
                        }
                    }
                }
                official._test_fenceEngine()
                await official._test_drainAllPipelines()
                for packet in officialOut.drain() {
                    moved = true
                    guard let data = packet.toBinaryData(padding: false) else { continue }
                    retro.receive(data, from: "p-OFFICIAL")
                }
                if !moved {
                    try? await Task.sleep(nanoseconds: 150_000_000)   // minuteries de l'officiel
                    official._test_fenceEngine()
                    await official._test_drainAllPipelines()
                    if retroSide.outbound.isEmpty { return }
                }
            }
        }
    }

    static func makeBench(linkLimit: Int) async -> Bench {
        SecureLogger.minimumLevel = .debug
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("retro-interop-\(UUID().uuidString)", isDirectory: true)
        let keychain = MockKeychain()
        let official = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false,
            incomingFileStore: BLEIncomingFileStore(baseDirectory: root)
        )
        let capture = Capture()
        official.eventDelegate = capture
        let box = PacketBox()
        official._test_onOutboundPacket = { box.record($0) }
        official.setNickname("officiel")

        let side = RetroSide()
        let retro = BitchatCore.MeshEngine(identity: BitchatCore.MeshIdentity(nickname: "retro"))
        retro.delegate = side
        var bench = Bench(official: official, capture: capture, officialOut: box,
                          retro: retro, retroSide: side, linkLimit: linkLimit)
        official._test_forceAnnounce()
        retro.sendAnnounce()
        await bench.pump()
        return bench
    }

    // MARK: Contenus réalistes

    static func jpeg(noise: Bool = false) -> Data {
        let w = 448, h = 336
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for y in stride(from: 0, to: h, by: 8) {
            ctx.setFillColor(red: CGFloat(y) / CGFloat(h), green: 0.4, blue: 0.7, alpha: 1)
            ctx.fill(CGRect(x: 0, y: y, width: w, height: 8))
        }
        if noise {
            var rng = SystemRandomNumberGenerator()
            for _ in 0..<6000 {
                ctx.setFillColor(red: .random(in: 0...1, using: &rng), green: .random(in: 0...1, using: &rng),
                                 blue: .random(in: 0...1, using: &rng), alpha: 1)
                ctx.fill(CGRect(x: Int.random(in: 0..<w), y: Int.random(in: 0..<h), width: 3, height: 3))
            }
        }
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    /// Comme l'enregistreur de RetroBitchat : AAC 16 kHz mono 16 kbit/s, .m4a.
    static func m4a(seconds: Double = 4) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("retro-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let frames = AVAudioFrameCount(16_000 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 0.05)) * 0.3 }
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 16_000,
            ])
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    static func dumpLogs(_ title: String, bench: Bench) {
        print("\n==================== \(title) ====================")
        print("trames RetroBitchat remises à l'officiel : \(bench.ingested)")
        print("--- journal RetroBitchat ---")
        for e in BitchatCore.MeshDiagnostics.shared.snapshot.suffix(60) { print("R| \(e.text)") }
        print("--- journal officiel (SecureLogger) ---")
        for e in SecureLogger.recentEntries(minLevel: .debug).suffix(250) {
            print("O| [\(e.level.rawValue)] [\(e.category)] \(e.message)")
        }
        print("--- messages livrés à l'interface de l'officiel ---")
        for m in bench.capture.snapshot() { print("O| ✉︎ \(m.isPrivate ? "privé" : "public") : \(m.content)") }
        print("==================== fin \(title) ====================\n")
    }

    // MARK: Tests

    @Test(arguments: [514, 182])
    func privatePhotoAndVoiceReachOfficial(linkLimit: Int) async throws {
        BitchatCore.MeshDiagnostics.shared.clear()
        var bench = await Self.makeBench(linkLimit: linkLimit)
        let officialID = try #require(bench.officialID, "RetroBitchat ne voit pas l'officiel")
        let capture = bench.capture

        _ = bench.retro.sendPrivateMessage("salut", to: officialID)
        await bench.pump()
        let before = capture.snapshot().count

        let photo = Self.jpeg()
        _ = bench.retro.sendPrivateFile(photo, fileName: "img_\(UUID().uuidString).jpg",
                                         mimeType: "image/jpeg", to: officialID)
        await bench.pump()
        _ = await TestHelpers.waitUntil({ capture.snapshot().count > before }, timeout: 5)
        let afterPhoto = capture.snapshot().count

        let voice = try Self.m4a()
        _ = bench.retro.sendPrivateFile(voice, fileName: "voice_\(UUID().uuidString).m4a",
                                         mimeType: "audio/mp4", to: officialID)
        await bench.pump()
        _ = await TestHelpers.waitUntil({ capture.snapshot().count > afterPhoto }, timeout: 5)
        await bench.pump()

        Self.dumpLogs("PRIVÉ, lien \(linkLimit) o (photo \(photo.count) o, vocal \(voice.count) o)", bench: bench)
        let delivered = capture.snapshot()
        #expect(delivered.contains { $0.isPrivate && $0.content.contains("img_") }, "photo privée non livrée")
        #expect(delivered.contains { $0.isPrivate && $0.content.contains("voice_") }, "vocal privé non livré")
    }

    /// Comme sur le téléphone : l'interface de l'officiel (ChatViewModel)
    /// branchée sur son BLEService. Dit si la photo et le vocal arrivent dans
    /// la conversation, et ce qu'il renvoie comme accusés.
    @Test @MainActor
    func privateMediaShowsInOfficialConversation() async throws {
        BitchatCore.MeshDiagnostics.shared.clear()
        SecureLogger.minimumLevel = .debug
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let identityManager = MockIdentityManager(keychain)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("retro-interop-ui-\(UUID().uuidString)", isDirectory: true)
        let official = BLEService(keychain: keychain, idBridge: idBridge, identityManager: identityManager,
                                  initializeBluetoothManagers: false,
                                  incomingFileStore: BLEIncomingFileStore(baseDirectory: root))
        let suite = "retro-interop-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suite) ?? .standard
        defer { storage.removePersistentDomain(forName: suite) }
        let vm = ChatViewModel(keychain: keychain, idBridge: idBridge, identityManager: identityManager,
                               transport: official, locationManager: LocationChannelManager(storage: storage),
                               userDefaults: storage)
        let box = PacketBox()
        official._test_onOutboundPacket = { box.record($0) }
        official.setNickname("officiel")
        let side = RetroSide()
        let retro = BitchatCore.MeshEngine(identity: BitchatCore.MeshIdentity(nickname: "retro"))
        retro.delegate = side
        var bench = Bench(official: official, capture: Capture(), officialOut: box,
                          retro: retro, retroSide: side, linkLimit: 514)
        // Le ChatViewModel démarre des tâches (pseudo, identité) : on le laisse s'installer.
        try? await Task.sleep(nanoseconds: 500_000_000)
        for _ in 0..<5 {
            official._test_forceAnnounce()
            retro.sendAnnounce()
            await bench.pump()
            if bench.officialID != nil { break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        print("officiel myPeerID=\(official.myPeerID.id) ; RetroBitchat connaît : \(retro.knownPeers.map { "\($0.nickname) \($0.peerID.id)" })")
        if retro.knownPeers.isEmpty {
            print("--- RetroBitchat ---")
            for e in BitchatCore.MeshDiagnostics.shared.snapshot { print("R| \(e.text)") }
            print("--- journal officiel (pas d'annonce reçue) ---")
            for e in SecureLogger.recentEntries(minLevel: .debug).suffix(120) { print("O| [\(e.category)] \(e.message)") }
        }
        let officialID = try #require(bench.officialID ?? retro.knownPeers.first?.peerID, "RetroBitchat ne voit pas l'officiel")

        _ = retro.sendPrivateMessage("salut depuis RetroBitchat", to: officialID)
        await bench.pump()
        let photo = Self.jpeg()
        let sentPhoto = retro.sendPrivateFile(photo, fileName: "img_\(UUID().uuidString).jpg",
                                              mimeType: "image/jpeg", to: officialID)
        await bench.pump()
        let voice = try Self.m4a()
        let sentVoice = retro.sendPrivateFile(voice, fileName: "voice_\(UUID().uuidString).m4a",
                                              mimeType: "audio/mp4", to: officialID)
        for _ in 0..<10 { await bench.pump(); try? await Task.sleep(nanoseconds: 200_000_000) }

        print("\n==================== INTERFACE OFFICIELLE ====================")
        print("RetroBitchat a envoyé : photo id=\(sentPhoto?.id ?? "?") vocal id=\(sentVoice?.id ?? "?")")
        var all: [BitFoundation.BitchatMessage] = []
        for (peer, messages) in vm.privateChats {
            print("conversation \(peer.id) : \(messages.count) message(s)")
            for m in messages {
                print("  • id=\(m.id) privé=\(m.isPrivate) de=\(m.senderPeerID?.id ?? "?") : \(m.content)")
                all.append(m)
            }
        }
        if vm.privateChats.isEmpty { print("aucune conversation privée") }
        print("--- accusés et réponses vus par RetroBitchat ---")
        for e in BitchatCore.MeshDiagnostics.shared.snapshot where e.text.contains("accusé") || e.text.contains("chiffré de") {
            print("R| \(e.text)")
        }
        print("--- journal officiel ---")
        for e in SecureLogger.recentEntries(minLevel: .debug).suffix(300) {
            print("O| [\(e.level.rawValue)] [\(e.category)] \(e.message)")
        }
        print("==================== fin INTERFACE OFFICIELLE ====================\n")
        #expect(all.contains { $0.content.contains("salut depuis RetroBitchat") }, "texte absent de la conversation")
        #expect(all.contains { $0.content.contains("img_") }, "photo absente de la conversation")
        #expect(all.contains { $0.content.contains("voice_") }, "vocal absent de la conversation")
    }

    /// Même chose au rythme réel du téléphone (3 trames/s, ~20 s par fichier).
    @Test
    func privateMediaAtPhonePace() async throws {
        BitchatCore.MeshDiagnostics.shared.clear()
        var bench = await Self.makeBench(linkLimit: 514)
        let officialID = try #require(bench.officialID, "RetroBitchat ne voit pas l'officiel")
        let capture = bench.capture
        _ = bench.retro.sendPrivateMessage("salut", to: officialID)
        await bench.pump()
        bench.framesPerTick = 1
        // Photo de taille réelle (~25-50 Ko) : bruit pour que le JPEG ne se compresse pas.
        let photo = Self.jpeg(noise: true)
        _ = bench.retro.sendPrivateFile(photo, fileName: "img_\(UUID().uuidString).jpg", mimeType: "image/jpeg", to: officialID)
        await bench.pump()
        let voice = try Self.m4a(seconds: 12)
        _ = bench.retro.sendPrivateFile(voice, fileName: "voice_\(UUID().uuidString).m4a", mimeType: "audio/mp4", to: officialID)
        await bench.pump()
        bench.framesPerTick = 0
        for _ in 0..<5 { await bench.pump(); try? await Task.sleep(nanoseconds: 300_000_000) }
        Self.dumpLogs("PRIVÉ AU RYTHME DU TÉLÉPHONE (photo \(photo.count) o, vocal \(voice.count) o)", bench: bench)
        let delivered = capture.snapshot()
        #expect(delivered.contains { $0.isPrivate && $0.content.contains("img_") }, "photo privée non livrée au rythme réel")
        #expect(delivered.contains { $0.isPrivate && $0.content.contains("voice_") }, "vocal privé non livré au rythme réel")
    }

    @Test
    func publicPhotoAtPhonePace() async throws {
        BitchatCore.MeshDiagnostics.shared.clear()
        var bench = await Self.makeBench(linkLimit: 514)
        let capture = bench.capture
        bench.framesPerTick = 1
        let photo = Self.jpeg(noise: true)
        _ = bench.retro.sendPublicFile(photo, fileName: "img_\(UUID().uuidString).jpg", mimeType: "image/jpeg")
        await bench.pump()
        bench.framesPerTick = 0
        for _ in 0..<5 { await bench.pump(); try? await Task.sleep(nanoseconds: 300_000_000) }
        Self.dumpLogs("PUBLIC AU RYTHME DU TÉLÉPHONE (photo \(photo.count) o)", bench: bench)
        #expect(capture.snapshot().contains { !$0.isPrivate && $0.content.contains("img_") }, "photo publique non livrée au rythme réel")
    }

    @Test(arguments: [514, 182])
    func publicPhotoReachesOfficial(linkLimit: Int) async throws {
        BitchatCore.MeshDiagnostics.shared.clear()
        var bench = await Self.makeBench(linkLimit: linkLimit)
        let capture = bench.capture
        let photo = Self.jpeg()
        _ = bench.retro.sendPublicFile(photo, fileName: "img_\(UUID().uuidString).jpg", mimeType: "image/jpeg")
        await bench.pump()
        _ = await TestHelpers.waitUntil({ !capture.snapshot().isEmpty }, timeout: 5)
        Self.dumpLogs("PUBLIC, lien \(linkLimit) o (photo \(photo.count) o)", bench: bench)
        #expect(capture.snapshot().contains { !$0.isPrivate && $0.content.contains("img_") }, "photo publique non livrée")
    }
}
