//
// NostrService.swift
// RetroBitchat
//
// Mode « en ligne » compatible bitchat : canaux de discussion par zone
// (geohash) et messages privés dans ces canaux, via les relais Nostr les
// plus proches de la zone. Utile en coupure partielle, quand certains ont
// encore du réseau. N'est jamais nécessaire au mesh Bluetooth.
//

import CoreLocation
import Foundation
import Security
import BitchatCore

extension Notification.Name {
    static let nostrChanged = Notification.Name("RetroBitchat.nostrChanged")
}

/// Niveaux de canal, comme bitchat.
enum GeohashLevel: Int, CaseIterable {
    case block = 7, neighborhood = 6, city = 5, province = 4, region = 2

    var title: String {
        switch self {
        case .block: return "Pâté de maisons"
        case .neighborhood: return "Quartier"
        case .city: return "Ville"
        case .province: return "Département"
        case .region: return "Région"
        }
    }
}

struct GeohashDM: Equatable {
    let id: String
    let peerPubkey: String
    let peerName: String
    let text: String
    let date: Date
    let isOwn: Bool
}

final class NostrService: NSObject, CLLocationManagerDelegate {

    static let shared = NostrService()

    // État lu par l'interface (file principale).
    private(set) var location: CLLocation?
    private(set) var locationStatus = "Position inconnue"
    private(set) var activeGeohash: String?
    private(set) var messages: [String: [GeohashMessage]] = [:]      // par geohash
    private(set) var dms: [String: [GeohashDM]] = [:]               // par clé du correspondant
    private(set) var connectedRelays = 0

    private let locationManager = CLLocationManager()
    private var sockets: [String: WebSocketClient] = [:]
    private var openRelays: Set<String> = []
    private var seenEvents: Set<String> = []
    private var names: [String: String] = [:]                        // clé → pseudo#xxxx
    private lazy var directory: GeoRelayDirectory = {
        guard let url = Bundle.main.url(forResource: "online_relays_gps", withExtension: "csv"),
              let csv = try? String(contentsOf: url, encoding: .utf8) else { return GeoRelayDirectory(csv: "") }
        return GeoRelayDirectory(csv: csv)
    }()
    private static let fallbackRelays = ["wss://relay.damus.io", "wss://nos.lol", "wss://relay.primal.net"]

    // MARK: - Position

    func requestLocation() {
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        switch CLLocationManager.authorizationStatus() {
        case .notDetermined: locationManager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            locationStatus = "Position refusée (Réglages › Confidentialité)"
            post()
        default: locationManager.requestLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didChangeAuthorization status: CLAuthorizationStatus) {
        if status == .authorizedWhenInUse || status == .authorizedAlways { manager.requestLocation() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        location = last
        locationStatus = "Position trouvée (±\(Int(last.horizontalAccuracy)) m)"
        post()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        locationStatus = "Position indisponible"
        post()
    }

    func geohash(for level: GeohashLevel) -> String? {
        guard let c = location?.coordinate else { return nil }
        return Geohash.encode(latitude: c.latitude, longitude: c.longitude, precision: level.rawValue)
    }

    // MARK: - Canaux

    /// Rejoint un canal : connexion aux relais proches et abonnements.
    func join(_ geohash: String) {
        activeGeohash = geohash
        var relays = directory.closestRelays(toGeohash: geohash, count: 5)
        if relays.isEmpty { relays = Self.fallbackRelays }
        // Ferme les relais qui ne servent plus.
        for (url, socket) in sockets where !relays.contains(url) {
            socket.close(); sockets[url] = nil; openRelays.remove(url)
        }
        for url in relays where sockets[url] == nil { connect(url) }
        for url in openRelays { subscribe(on: url) }
        post()
    }

    func leaveChannel() {
        activeGeohash = nil
        for socket in sockets.values { socket.close() }
        sockets.removeAll(); openRelays.removeAll()
        connectedRelays = 0
        post()
    }

    func send(_ text: String) {
        guard let geohash = activeGeohash, let key = try? identity(for: geohash),
              let event = try? GeohashChannel.makeMessage(text, geohash: geohash,
                                                          nickname: MeshService.shared.nickname, key: key),
              let json = try? event.jsonString() else { return }
        publish(json)
        if let msg = GeohashChannel.parse(event, ownPubkey: key.publicKeyHex) { add(msg) }
    }

    func sendDM(_ text: String, to peerPubkey: String) {
        guard let geohash = activeGeohash, let key = try? identity(for: geohash) else { return }
        let id = UUID().uuidString
        guard let wrap = try? NostrDirectMessages.wrap(content: text, messageID: id, to: peerPubkey, from: key),
              let json = try? wrap.jsonString() else { return }
        publish(json)
        appendDM(GeohashDM(id: id, peerPubkey: peerPubkey, peerName: displayName(peerPubkey),
                           text: text, date: Date(), isOwn: true))
    }

    func displayName(_ pubkey: String) -> String {
        names[pubkey] ?? "anon#\(pubkey.suffix(4))"
    }

    // MARK: - Relais

    private func connect(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        let socket = WebSocketFactory.make(url: url)
        sockets[urlString] = socket
        socket.onOpen = { [weak self] in
            DispatchQueue.main.async {
                guard let self = self, self.sockets[urlString] != nil else { return }
                self.openRelays.insert(urlString)
                self.connectedRelays = self.openRelays.count
                self.subscribe(on: urlString)
                self.post()
            }
        }
        socket.onText = { [weak self] text in
            DispatchQueue.main.async { self?.handle(text) }
        }
        socket.onClose = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.openRelays.remove(urlString)
                self.connectedRelays = self.openRelays.count
                guard self.sockets[urlString] === socket else { return }
                self.sockets[urlString] = nil
                self.post()
                // Nouvelle tentative si le canal est toujours actif.
                if let gh = self.activeGeohash {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                        if self.activeGeohash == gh, self.sockets[urlString] == nil { self.connect(urlString) }
                    }
                }
            }
        }
        socket.connect()
    }

    private func subscribe(on url: String) {
        guard let geohash = activeGeohash, let socket = sockets[url],
              let key = try? identity(for: geohash) else { return }
        let since = Date().addingTimeInterval(-3600)
        send(["REQ", "rb-ch", GeohashChannel.filter(geohash: geohash, since: since)], on: socket)
        send(["REQ", "rb-dm", NostrDirectMessages.filter(for: key.publicKeyHex,
                                                         since: Date().addingTimeInterval(-3 * 24 * 3600))], on: socket)
    }

    private func send(_ array: [Any], on socket: WebSocketClient) {
        guard let data = try? JSONSerialization.data(withJSONObject: array),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(text)
    }

    private func publish(_ eventJSON: String) {
        let message = "[\"EVENT\",\(eventJSON)]"
        for url in openRelays { sockets[url]?.send(message) }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
              array.count >= 3, (array[0] as? String) == "EVENT",
              let dict = array[2] as? [String: Any],
              let event = try? NostrEvent(from: dict),
              seenEvents.insert(event.id).inserted else { return }
        if seenEvents.count > 5000 { seenEvents.removeAll() }
        guard let geohash = activeGeohash, let key = try? identity(for: geohash) else { return }

        if event.kind == NostrKind.ephemeralEvent.rawValue,
           let msg = GeohashChannel.parse(event, ownPubkey: key.publicKeyHex), msg.geohash == geohash {
            names[msg.pubkey] = msg.displayName
            add(msg)
        } else if event.kind == NostrKind.giftWrap.rawValue,
                  let pm = NostrDirectMessages.unwrap(event, with: key) {
            appendDM(GeohashDM(id: pm.messageID, peerPubkey: pm.senderPubkey,
                               peerName: displayName(pm.senderPubkey), text: pm.content,
                               date: pm.date, isOwn: false))
        }
    }

    private func add(_ msg: GeohashMessage) {
        var list = messages[msg.geohash] ?? []
        guard !list.contains(where: { $0.id == msg.id }) else { return }
        list.append(msg)
        list.sort { $0.date < $1.date }
        if list.count > 500 { list.removeFirst(list.count - 500) }
        messages[msg.geohash] = list
        post()
    }

    private func appendDM(_ dm: GeohashDM) {
        var list = dms[dm.peerPubkey] ?? []
        guard !list.contains(where: { $0.id == dm.id && $0.isOwn == dm.isOwn }) else { return }
        list.append(dm)
        list.sort { $0.date < $1.date }
        dms[dm.peerPubkey] = list
        post()
    }

    private func post() {
        NotificationCenter.default.post(name: .nostrChanged, object: nil)
    }

    // MARK: - Identités par zone

    private var cachedKeys: [String: NostrKeyPair] = [:]

    func identity(for geohash: String) throws -> NostrKeyPair {
        if let k = cachedKeys[geohash] { return k }
        let key = try NostrKeyPair.forGeohash(geohash, seed: Self.seed())
        cachedKeys[geohash] = key
        return key
    }

    private static func seed() -> Data {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "retrobitchat.nostr",
                                    kSecAttrAccount as String: "seed",
                                    kSecReturnData as String: true]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data {
            return data
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, &bytes)
        let seed = Data(bytes)
        SecItemAdd([kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "retrobitchat.nostr",
                    kSecAttrAccount as String: "seed",
                    kSecValueData as String: seed,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary, nil)
        return seed
    }
}
