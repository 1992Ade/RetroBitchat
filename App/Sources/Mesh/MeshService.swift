//
// MeshService.swift
// RetroBitchat
//
// Relie le moteur mesh (BitchatCore) au Bluetooth, garde l'identité dans le
// trousseau et publie les événements vers l'interface (file principale).
//

import Foundation
import Security
import BitchatCore

extension Notification.Name {
    static let meshMessagesChanged = Notification.Name("RetroBitchat.meshMessagesChanged")
    static let meshPeersChanged = Notification.Name("RetroBitchat.meshPeersChanged")
    static let meshStateChanged = Notification.Name("RetroBitchat.meshStateChanged")
}

final class MeshService: NSObject {

    static let shared = MeshService()

    /// Annonce périodique (en plus de l'annonce à chaque nouveau lien).
    static let announceInterval: TimeInterval = 30
    /// Un pair silencieux plus longtemps que ça disparaît de la liste.
    static let peerTimeout: TimeInterval = 180
    static let maxStoredMessages = 500

    private let transport = BLETransport()
    private var engine: MeshEngine!
    private var timer: DispatchSourceTimer?

    // État lu par l'interface (file principale uniquement).
    private(set) var messages: [MeshPublicMessage] = []
    private(set) var peers: [MeshPeer] = []
    private(set) var linkCount = 0
    private(set) var radioState: BLETransport.RadioState = .unknown
    private(set) var nickname: String = ""
    private(set) var myPeerID: String = ""
    private(set) var fingerprint: String = ""

    private override init() {
        super.init()
    }

    func start() {
        let identity = IdentityStore.loadOrCreate()
        nickname = identity.nickname
        myPeerID = identity.peerID.id
        fingerprint = identity.fingerprint
        engine = MeshEngine(identity: identity)
        engine.delegate = self
        transport.delegate = self
        transport.start()

        let timer = DispatchSource.makeTimerSource(queue: transport.queue)
        timer.schedule(deadline: .now() + 5, repeating: Self.announceInterval, leeway: .seconds(3))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.engine.sendAnnounce()
            self.engine.expirePeers(silentFor: Self.peerTimeout)
            self.publishPeers()
        }
        timer.resume()
        self.timer = timer
    }

    // MARK: - Actions de l'interface

    func sendPublicMessage(_ text: String) {
        transport.queue.async {
            guard let message = self.engine.sendPublicMessage(text) else { return }
            DispatchQueue.main.async { self.append(message) }
        }
    }

    func setNickname(_ newValue: String) {
        let cleaned = String(newValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        guard !cleaned.isEmpty else { return }
        nickname = cleaned
        IdentityStore.saveNickname(cleaned)
        transport.queue.async {
            self.engine.setNickname(cleaned)
            self.engine.sendAnnounce()
        }
        NotificationCenter.default.post(name: .meshStateChanged, object: nil)
    }

    /// À appeler quand l'app se ferme proprement.
    func announceLeave() {
        transport.queue.sync { engine?.sendLeave() }
    }

    // MARK: - Interne

    private func append(_ message: MeshPublicMessage) {
        guard !messages.contains(where: { $0.id == message.id }) else { return }
        messages.append(message)
        messages.sort { $0.timestamp < $1.timestamp }
        if messages.count > Self.maxStoredMessages {
            messages.removeFirst(messages.count - Self.maxStoredMessages)
        }
        NotificationCenter.default.post(name: .meshMessagesChanged, object: nil)
    }

    /// À appeler sur la file du transport.
    private func publishPeers() {
        let snapshot = engine.knownPeers
        let links = transport.linkCount
        let radio = transport.radioState
        DispatchQueue.main.async {
            self.peers = snapshot
            self.linkCount = links
            self.radioState = radio
            NotificationCenter.default.post(name: .meshPeersChanged, object: nil)
            NotificationCenter.default.post(name: .meshStateChanged, object: nil)
        }
    }
}

// MARK: - MeshEngineDelegate (file du transport)

extension MeshService: MeshEngineDelegate {
    func meshEngine(_ engine: MeshEngine, broadcast packet: BitchatPacket,
                    excluding link: MeshLinkID?, delayMs: Int) {
        if delayMs <= 0 {
            transport.broadcast(packet, excluding: link)
        } else {
            transport.queue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
                self.transport.broadcast(packet, excluding: link)
            }
        }
    }

    func meshEngine(_ engine: MeshEngine, didProduce event: MeshEvent) {
        switch event {
        case .publicMessage(let message):
            DispatchQueue.main.async { self.append(message) }
        case .peerUpdated, .peerLeft:
            publishPeers()
        }
    }
}

// MARK: - BLETransportDelegate (file du transport)

extension MeshService: BLETransportDelegate {
    func transport(_ transport: BLETransport, didReceive data: Data, from link: MeshLinkID) {
        engine.receive(data, from: link)
    }

    func transport(_ transport: BLETransport, linkDidOpen link: MeshLinkID) {
        engine.directLinkCount = transport.linkCount
        engine.sendAnnounce()
    }

    func transportStateDidChange(_ transport: BLETransport) {
        engine.directLinkCount = transport.linkCount
        publishPeers()
    }
}

// MARK: - Identité persistante

enum IdentityStore {
    private static let service = "retrobitchat.identity"
    private static let nicknameKey = "retrobitchat.nickname"

    static func loadOrCreate() -> MeshIdentity {
        let nickname = UserDefaults.standard.string(forKey: nicknameKey)
            ?? "anon\(Int.random(in: 1000...9999))"
        UserDefaults.standard.set(nickname, forKey: nicknameKey)

        if let noise = read("noiseSeed"), let signing = read("signingSeed"),
           let identity = try? MeshIdentity(noiseSeed: noise, signingSeed: signing, nickname: nickname) {
            return identity
        }
        let identity = MeshIdentity(nickname: nickname)
        write("noiseSeed", identity.noiseSeed)
        write("signingSeed", identity.signingSeed)
        return identity
    }

    static func saveNickname(_ nickname: String) {
        UserDefaults.standard.set(nickname, forKey: nicknameKey)
    }

    private static func read(_ account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func write(_ account: String, _ data: Data) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        // Disponible après le premier déverrouillage : le mesh tourne écran verrouillé.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
