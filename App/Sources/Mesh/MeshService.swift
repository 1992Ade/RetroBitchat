//
// MeshService.swift
// RetroBitchat
//
// Relie le moteur mesh (BitchatCore) au Bluetooth, garde l'identité dans le
// trousseau et publie les événements vers l'interface (file principale).
//

import Foundation
import Security
import UIKit
import UserNotifications
import BitchatCore

extension Notification.Name {
    static let meshMessagesChanged = Notification.Name("RetroBitchat.meshMessagesChanged")
    static let meshPeersChanged = Notification.Name("RetroBitchat.meshPeersChanged")
    static let meshStateChanged = Notification.Name("RetroBitchat.meshStateChanged")
    static let meshPrivateChanged = Notification.Name("RetroBitchat.meshPrivateChanged")
}

final class MeshService: NSObject {

    /// Modes d'énergie.
    enum EnergyMode: String, CaseIterable {
        case normal, economy, relay

        var title: String {
            switch self {
            case .normal: return "Normal"
            case .economy: return "Économie de batterie"
            case .relay: return "Relais seul"
            }
        }

        var explanation: String {
            switch self {
            case .normal: return "Scan permanent, jusqu'à 6 liens. Meilleure réactivité."
            case .economy: return "Scan 10 s sur 30, 3 liens, annonces espacées. Pour tenir longtemps sans recharge."
            case .relay: return "Appareil dédié au relais (branché, posé en hauteur) : 8 liens, écran toujours allumé, statistiques."
            }
        }

        var tuning: BLETransport.Tuning {
            switch self {
            case .normal: return .init(maxOutgoingLinks: 6, scanOnSeconds: 0, scanOffSeconds: 0)
            case .economy: return .init(maxOutgoingLinks: 3, scanOnSeconds: 10, scanOffSeconds: 20)
            case .relay: return .init(maxOutgoingLinks: 8, scanOnSeconds: 0, scanOffSeconds: 0)
            }
        }

        var announceInterval: TimeInterval { self == .economy ? 60 : 30 }
    }

    private static let energyModeKey = "retrobitchat.energyMode"
    private(set) var energyMode: EnergyMode =
        EnergyMode(rawValue: UserDefaults.standard.string(forKey: "retrobitchat.energyMode") ?? "") ?? .normal
    /// Statistiques (mode relais).
    private(set) var relayedCount = 0
    private(set) var carriedMailCount = 0

    static let shared = MeshService()

    /// Annonce périodique (en plus de l'annonce à chaque nouveau lien).
    static let announceInterval: TimeInterval = 30
    /// Un pair silencieux plus longtemps que ça disparaît de la liste.
    static let peerTimeout: TimeInterval = 180
    static let maxStoredMessages = 500

    private let transport = BLETransport()
    private var engine: MeshEngine!
    private var timer: DispatchSourceTimer?
    private var syncTimer: DispatchSourceTimer?

    // État lu par l'interface (file principale uniquement).
    private(set) var messages: [MeshPublicMessage] = []
    private(set) var peers: [MeshPeer] = []
    private(set) var linkCount = 0
    private(set) var radioState: BLETransport.RadioState = .unknown
    private(set) var nickname: String = ""
    private(set) var myPeerID: String = ""
    private(set) var fingerprint: String = ""
    /// Conversations privées, par identifiant de pair.
    private(set) var conversations: [String: [MeshPrivateMessage]] = [:]
    /// Messages non lus par conversation privée (clé = identifiant du pair).
    private(set) var unreadCounts: [String: Int] = [:]
    var unreadPeers: Set<String> { Set(unreadCounts.filter { $0.value > 0 }.keys) }
    /// Messages du salon public arrivés pendant qu'on ne le regardait pas.
    private(set) var publicUnread = 0
    /// Mis à jour par l'écran du salon public.
    var isViewingPublicChat = false
    var totalUnread: Int { publicUnread + unreadCounts.values.reduce(0, +) }
    /// Fichiers (photos, vocaux) du salon public et des conversations privées.
    private(set) var publicFiles: [MeshFile] = []
    private(set) var privateFiles: [String: [MeshFile]] = [:]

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
        transport.ownSenderID = identity.peerIDData
        transport.start()

        let syncTimer = DispatchSource.makeTimerSource(queue: transport.queue)
        syncTimer.schedule(deadline: .now() + 8, repeating: 5, leeway: .seconds(1))
        syncTimer.setEventHandler { [weak self] in self?.engine.syncTick() }
        syncTimer.resume()
        self.syncTimer = syncTimer

        let timer = DispatchSource.makeTimerSource(queue: transport.queue)
        timer.schedule(deadline: .now() + 5, repeating: energyMode.announceInterval, leeway: .seconds(3))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.engine.sendAnnounce()
            self.engine.retryStalledHandshakes()
            self.engine.expirePeers(silentFor: Self.peerTimeout)
            self.publishPeers()
        }
        timer.resume()
        self.timer = timer
        applyEnergyMode()

        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.enterBackground()
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.transport.queue.async {
                self.transport.isInBackground = false
                self.maintenanceIfDue(force: true)
            }
        }
    }

    /// En arrière-plan, iOS suspend l'app entre deux événements Bluetooth :
    /// les minuteries ne tournent plus. L'entretien (annonce, rattrapage,
    /// expiration) se fait donc à chaque trame reçue, s'il est dû.
    private var lastMaintenance = Date.distantPast

    private func maintenanceIfDue(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastMaintenance) >= energyMode.announceInterval else { return }
        lastMaintenance = now
        engine.sendAnnounce()
        engine.syncTick(now: now)
        engine.retryStalledHandshakes(now: now)
        engine.expirePeers(silentFor: Self.peerTimeout, now: now)
        publishPeers()
    }

    private func enterBackground() {
        // Quelques secondes pour finir d'envoyer ce qui est en cours.
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(task) }
        transport.queue.async {
            self.transport.isInBackground = true
            self.engine.sendAnnounce()
            self.transport.queue.asyncAfter(deadline: .now() + 5) {
                DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) }
            }
        }
    }

    func setEnergyMode(_ mode: EnergyMode) {
        energyMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.energyModeKey)
        applyEnergyMode()
        NotificationCenter.default.post(name: .meshStateChanged, object: nil)
    }

    private func applyEnergyMode() {
        let mode = energyMode
        UIApplication.shared.isIdleTimerDisabled = (mode == .relay)
        transport.queue.async {
            self.transport.tuning = mode.tuning
            self.timer?.schedule(deadline: .now() + mode.announceInterval,
                                 repeating: mode.announceInterval, leeway: .seconds(3))
        }
    }

    // MARK: - Actions de l'interface

    func sendPublicMessage(_ text: String) {
        transport.queue.async {
            guard let message = self.engine.sendPublicMessage(text) else { return }
            DispatchQueue.main.async { self.append(message) }
        }
    }

    func sendPrivateMessage(_ text: String, to peerID: PeerID) {
        transport.queue.async {
            guard let message = self.engine.sendPrivateMessage(text, to: peerID) else { return }
            DispatchQueue.main.async { self.appendPrivate(message) }
        }
    }

    /// Marque la conversation comme lue et envoie les accusés de lecture.
    func markConversationRead(_ peerID: PeerID) {
        guard unreadCounts.removeValue(forKey: peerID.id) != nil else { return }
        updateBadge()
        let ids = (conversations[peerID.id] ?? []).filter { !$0.isOwn }.suffix(20).map(\.id)
        transport.queue.async {
            for id in ids { self.engine.sendReadReceipt(for: id, to: peerID) }
        }
        NotificationCenter.default.post(name: .meshPrivateChanged, object: nil)
    }

    func nickname(for peerID: PeerID) -> String {
        peers.first { $0.peerID == peerID }?.nickname
            ?? conversations[peerID.id]?.last?.peerNickname
            ?? String(peerID.id.prefix(8))
    }

    private func appendPrivate(_ message: MeshPrivateMessage) {
        var list = conversations[message.peerID.id] ?? []
        guard !list.contains(where: { $0.id == message.id && $0.isOwn == message.isOwn }) else { return }
        list.append(message)
        if list.count > Self.maxStoredMessages { list.removeFirst(list.count - Self.maxStoredMessages) }
        conversations[message.peerID.id] = list
        if !message.isOwn { incrementUnread(message.peerID.id) }
        NotificationCenter.default.post(name: .meshPrivateChanged, object: nil)
    }

    /// État d'envoi des fichiers privés (accusés de bitchat).
    private(set) var fileDelivery: [String: MeshDeliveryState] = [:]

    private func updateDelivery(_ messageID: String, peerID: PeerID, state: MeshDeliveryState) {
        if messageID.hasPrefix("media-"), privateFiles[peerID.id]?.contains(where: { $0.id == messageID }) == true {
            fileDelivery[messageID] = state
            NotificationCenter.default.post(name: .meshPrivateChanged, object: nil)
            return
        }
        guard var list = conversations[peerID.id],
              let index = list.lastIndex(where: { $0.id == messageID && $0.isOwn }) else { return }
        // Ne jamais reculer (ex. « lu » puis « délivré » arrivé en retard).
        let rank: [MeshDeliveryState: Int] = [.failed: 0, .sending: 1, .sent: 2, .carried: 2, .delivered: 3, .read: 4]
        guard (rank[state] ?? 0) > (rank[list[index].state] ?? 0) else { return }
        list[index].state = state
        conversations[peerID.id] = list
        NotificationCenter.default.post(name: .meshPrivateChanged, object: nil)
    }

    func sendFile(_ data: Data, fileName: String, mimeType: String, to peerID: PeerID?) {
        MeshDiagnostics.shared.log("📎 envoi demandé : \(fileName) (\(data.count) o) \(peerID.map { "vers " + $0.id.prefix(8) } ?? "au salon")")
        transport.queue.async {
            let file: MeshFile?
            if let peerID = peerID {
                file = self.engine.sendPrivateFile(data, fileName: fileName, mimeType: mimeType, to: peerID)
            } else {
                file = self.engine.sendPublicFile(data, fileName: fileName, mimeType: mimeType)
            }
            guard let sent = file else {
                MeshDiagnostics.shared.log("📎 ✗ le moteur a refusé le fichier")
                DispatchQueue.main.async { self.notifyFileFailure() }
                return
            }
            DispatchQueue.main.async { self.appendFile(sent) }
        }
    }

    private func notifyFileFailure() {
        guard let top = UIApplication.shared.keyWindow?.rootViewController else { return }
        var presenter = top
        while let next = presenter.presentedViewController { presenter = next }
        let alert = UIAlertController(title: "Envoi impossible",
                                      message: "Le fichier n'a pas pu être préparé. Voir Réglages › Journal.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter.present(alert, animated: true)
    }

    private func appendFile(_ file: MeshFile) {
        _ = MediaStore.save(file)
        if let peer = file.privatePeer {
            // Un fichier renvoyé après renégociation de session garde son identifiant stable.
            guard !(privateFiles[peer.id] ?? []).contains(where: { $0.id == file.id && $0.isOwn == file.isOwn }) else { return }
            privateFiles[peer.id, default: []].append(file)
            if !file.isOwn { incrementUnread(peer.id) }
            NotificationCenter.default.post(name: .meshPrivateChanged, object: nil)
        } else {
            guard !publicFiles.contains(where: { $0.id == file.id }) else { return }
            publicFiles.append(file)
            if !file.isOwn { incrementPublicUnread() }
            if publicFiles.count > 100 { publicFiles.removeFirst(publicFiles.count - 100) }
            NotificationCenter.default.post(name: .meshMessagesChanged, object: nil)
        }
    }

    /// Supprime une conversation privée (messages, photos, vocaux, non-lus).
    func deleteConversation(_ peerID: PeerID) {
        conversations.removeValue(forKey: peerID.id)
        for file in privateFiles.removeValue(forKey: peerID.id) ?? [] { MediaStore.delete(file) }
        unreadCounts.removeValue(forKey: peerID.id)
        updateBadge()
        NotificationCenter.default.post(name: .meshPrivateChanged, object: nil)
    }

    // MARK: - Non-lus et badge

    private func incrementUnread(_ key: String) {
        unreadCounts[key, default: 0] += 1
        updateBadge()
    }

    private func incrementPublicUnread() {
        guard !(isViewingPublicChat && UIApplication.shared.applicationState == .active) else { return }
        publicUnread += 1
        updateBadge()
    }

    func markPublicRead() {
        guard publicUnread > 0 else { return }
        publicUnread = 0
        updateBadge()
        NotificationCenter.default.post(name: .meshPrivateChanged, object: nil)
    }

    /// Pastille de l'icône = total des non-lus (salon + conversations).
    func updateBadge() {
        UIApplication.shared.applicationIconBadgeNumber = totalUnread
    }

    /// iOS exige l'autorisation des notifications pour afficher la pastille.
    func requestBadgePermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.badge]) { _, _ in
            DispatchQueue.main.async { self.updateBadge() }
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
        if !message.isOwn { incrementPublicUnread() }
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
        let relayed = engine.relayedCount
        let carried = engine.carriedMailCount
        DispatchQueue.main.async {
            self.peers = snapshot
            self.linkCount = links
            self.radioState = radio
            self.relayedCount = relayed
            self.carriedMailCount = carried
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

    func meshEngine(_ engine: MeshEngine, send packet: BitchatPacket, to link: MeshLinkID) {
        transport.send(packet, to: link)
    }

    func meshEngine(_ engine: MeshEngine, didProduce event: MeshEvent) {
        switch event {
        case .publicMessage(let message):
            DispatchQueue.main.async { self.append(message) }
        case .privateMessage(let message):
            DispatchQueue.main.async { self.appendPrivate(message) }
        case .deliveryUpdate(let id, let peerID, let state):
            DispatchQueue.main.async { self.updateDelivery(id, peerID: peerID, state: state) }
        case .file(let file):
            DispatchQueue.main.async { self.appendFile(file) }
        case .sessionEstablished:
            break
        case .peerUpdated, .peerLeft:
            publishPeers()
        }
    }
}

// MARK: - BLETransportDelegate (file du transport)

extension MeshService: BLETransportDelegate {
    func transport(_ transport: BLETransport, didReceive data: Data, from link: MeshLinkID) {
        engine.receive(data, from: link)
        maintenanceIfDue()
    }

    func transport(_ transport: BLETransport, linkDidOpen link: MeshLinkID) {
        engine.directLinkCount = transport.linkCount
        engine.sendAnnounce()
        // Rattrapage auprès du nouveau voisin, une fois l'annonce passée.
        transport.queue.asyncAfter(deadline: .now() + 2) { self.engine.requestSyncNow() }
        transport.queue.asyncAfter(deadline: .now() + 6) { self.engine.requestFileSyncNow() }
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
