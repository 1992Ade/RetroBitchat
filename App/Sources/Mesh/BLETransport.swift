//
// BLETransport.swift
// RetroBitchat
//
// Couche Bluetooth LE, compatible bitchat :
//   - même service et même caractéristique GATT ;
//   - chaque téléphone est à la fois central (il scanne et se connecte) et
//     périphérique (il s'annonce et accepte des connexions) ;
//   - une trame = un paquet bitchat encodé, fragmenté selon la taille du lien.
//
// Tout se passe sur une seule file série (`queue`), y compris les appels au
// MeshEngine, qui n'est pas thread-safe.
//

import CoreBluetooth
import Foundation
import BitchatCore

protocol BLETransportDelegate: AnyObject {
    /// Trame reçue sur un lien. Appelé sur la file du transport.
    func transport(_ transport: BLETransport, didReceive data: Data, from link: MeshLinkID)
    /// Un lien vient de s'ouvrir (on peut s'annoncer).
    func transport(_ transport: BLETransport, linkDidOpen link: MeshLinkID)
    /// Nombre de liens ou état radio modifié.
    func transportStateDidChange(_ transport: BLETransport)
}

final class BLETransport: NSObject {

    // Identifiants GATT du réseau principal bitchat.
    static let serviceUUID = CBUUID(string: "F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C")
    static let characteristicUUID = CBUUID(string: "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D")

    /// Réglages radio selon le mode d'énergie.
    struct Tuning: Equatable {
        var maxOutgoingLinks: Int
        /// Durée de scan active, puis pause (0 = scan permanent).
        var scanOnSeconds: TimeInterval
        var scanOffSeconds: TimeInterval
    }

    /// À modifier sur `queue`.
    var tuning = Tuning(maxOutgoingLinks: 6, scanOnSeconds: 0, scanOffSeconds: 0) {
        didSet { if tuning != oldValue { restartScanCycle() } }
    }
    private var scanCycleGeneration = 0

    /// En arrière-plan, les minuteries s'arrêtent : on passe en scan continu
    /// (iOS le ralentit lui-même) pour ne pas rester bloqué en phase « pause ».
    var isInBackground = false {
        didSet { if isInBackground != oldValue { restartScanCycle() } }
    }

    enum RadioState: Equatable {
        case unknown, poweredOff, unauthorized, unsupported, on
    }

    let queue = DispatchQueue(label: "retrobitchat.ble")
    weak var delegate: BLETransportDelegate?

    private var central: CBCentralManager!
    private var peripheralManager: CBPeripheralManager!
    private var localCharacteristic: CBMutableCharacteristic?

    // Liens où l'on est central : périphériques distants.
    private struct OutgoingLink {
        let peripheral: CBPeripheral
        var characteristic: CBCharacteristic?
        var pending: [Data] = []
        var overflowLogged = false
    }
    private var outgoing: [UUID: OutgoingLink] = [:]
    private var connecting: Set<UUID> = []
    /// Téléphones déjà signalés au journal, et dernière tentative de connexion
    /// (avec les doublons de scan, un même téléphone est vu plusieurs fois par seconde).
    private var seenPeripherals: Set<UUID> = []
    private var lastConnectAttempt: [UUID: Date] = [:]
    /// Appareils qui correspondent au scan sans être bitchat (collision du
    /// « overflow area » d'Apple : une autre app en arrière-plan), ignorés un temps.
    private var nonBitchatUntil: [UUID: Date] = [:]
    private var serviceDiscoveryRetries: [UUID: Int] = [:]
    private var fullServiceDiscoveryTried: Set<UUID> = []
    /// Connexions sortantes restées sans réponse, par téléphone. Typiquement
    /// l'officiel déjà connecté à nous dans l'autre sens : inutile d'insister.
    private var connectTimeouts: [UUID: Int] = [:]
    private var connectBackoffUntil: [UUID: Date] = [:]

    // Liens où l'on est périphérique : centraux abonnés.
    private var subscribed: [UUID: CBCentral] = [:]
    /// Dernière trame reçue par lien, et pair rattaché au lien (annonce directe
    /// reçue dessus). Sert à n'envoyer qu'une fois par pair, sur son lien vivant.
    private var lastRx: [MeshLinkID: Date] = [:]
    private var linkPeer: [MeshLinkID: Data] = [:]
    /// Centraux dont la file de notifications n'avance plus : écartés un temps.
    private var mutedUntil: [UUID: Date] = [:]
    private var backlogProgressAt = Date()
    private var watchdogArmed = false
    /// Scan suspendu pendant un envoi en plusieurs morceaux, comme l'officiel.
    private var scanPausedUntil: Date?
    private var scanPauseStartedAt: Date?
    private var notifyBacklog: [(data: Data, central: CBCentral)] = []
    /// Diagnostic : trames notifiées depuis le début d'un envoi en rafale.
    private var burstSent = 0, burstDropped = 0, burstPeakBacklog = 0

    private(set) var radioState: RadioState = .unknown

    override init() {
        super.init()
    }

    func start() {
        queue.async {
            guard self.central == nil else { return }
            // Identifiants de restauration : si iOS ferme l'app en arrière-plan,
            // il la relance au prochain événement Bluetooth et nous rend nos liens.
            self.central = CBCentralManager(delegate: self, queue: self.queue, options: [
                CBCentralManagerOptionRestoreIdentifierKey: "retrobitchat.central",
                CBCentralManagerOptionShowPowerAlertKey: true,
            ])
            // Pas de restauration côté périphérique : le service est republié
            // à chaque démarrage, sinon l'officiel ne peut plus nous écrire.
            self.peripheralManager = CBPeripheralManager(delegate: self, queue: self.queue, options: nil)
        }
    }

    /// Nombre de liens actifs (à appeler sur `queue`).
    var linkCount: Int {
        outgoing.values.filter { $0.characteristic != nil }.count + subscribed.count
    }

    // MARK: - Envoi

    /// Envoie `packet` sur tous les liens sauf `excluding`. À appeler sur `queue`.
    func broadcast(_ packet: BitchatPacket, excluding: MeshLinkID?) {
        let chosen = activeLinks(excluding: excluding)
        for (id, link) in outgoing {
            let linkID = Self.outgoingLinkID(id)
            guard chosen.contains(linkID), let characteristic = link.characteristic else { continue }
            let limit = link.peripheral.maximumWriteValueLength(for: .withoutResponse)
            let frames = MeshFraming.frames(for: packet, linkLimit: limit)
            if frames.count > 20 {
                MeshDiagnostics.shared.log("  ⇢ \(frames.count) fragments sur lien sortant (max \(min(limit, MeshFraming.maxFrameBytes)) o)")
            }
            warnIfAnnounceFragmented(packet, frames: frames.count, limit: limit)
            pauseScanForTrain(frames: frames.count)
            schedule(frames, spacingMs: MeshFraming.fragmentSpacingMs(for: packet)) { [weak self] frame in
                self?.write(frame, to: id, characteristic: characteristic)
            }
        }
        for (id, central) in subscribed where chosen.contains(Self.incomingLinkID(id)) {
            notify(packet, to: central)
        }
    }

    /// Liens à utiliser : un seul par pair rattaché (celui qui a reçu le plus
    /// récemment), plus les liens pas encore rattachés. Avant, tout partait sur
    /// chaque lien : deux connexions vers l'officiel = chaque photo envoyée deux
    /// fois, dont une sur un lien mort qui bloquait toute la file (journal du
    /// 20/12 : 326 trames coincées, annonces comprises). L'officiel envoie, lui,
    /// ses fichiers privés sur un seul lien.
    private func activeLinks(excluding: MeshLinkID?) -> Set<MeshLinkID> {
        let now = Date()
        var all = outgoing.compactMap { $0.value.characteristic != nil ? Self.outgoingLinkID($0.key) : nil }
        all += subscribed.keys.filter { (mutedUntil[$0] ?? .distantPast) <= now }.map(Self.incomingLinkID)
        let excludedPeer = excluding.flatMap { linkPeer[$0] }
        var chosen = Set<MeshLinkID>()
        var best: [Data: MeshLinkID] = [:]
        for link in all where link != excluding {
            guard let peer = linkPeer[link] else { chosen.insert(link); continue }
            if peer == excludedPeer { continue }
            if let current = best[peer], (lastRx[current] ?? .distantPast) >= (lastRx[link] ?? .distantPast) { continue }
            best[peer] = link
        }
        chosen.formUnion(best.values)
        return chosen
    }

    /// Note la réception et rattache le lien à l'expéditeur d'une annonce
    /// directe (ttl 7 : elle n'a pas été relayée).
    private func noteReceived(_ data: Data, on link: MeshLinkID) {
        lastRx[link] = Date()
        let base = data.startIndex
        guard data.count >= 24, data[base + 1] == MessageType.announce.rawValue, data[base + 2] == 7 else { return }
        let version = data[base]
        guard version == 1 || version == 2 else { return }
        let offset = version == 2 ? 16 : 14
        guard data.count >= offset + 8 else { return }
        let sender = Data(data[(base + offset)..<(base + offset + 8)])
        guard sender != ownSenderID else { return }
        if linkPeer[link] != sender { linkPeer[link] = sender }
    }

    // MARK: Pause du scan pendant les envois longs (comme l'officiel)

    /// L'officiel arrête de scanner dès qu'un envoi dépasse 4 morceaux : sur un
    /// vieil iPhone, le scan (surtout avec doublons) et les tentatives de
    /// connexion prennent le temps radio dont les notifications ont besoin.
    private func pauseScanForTrain(frames: Int) {
        guard frames > 4, let central = central, central.state == .poweredOn else { return }
        let until = Date().addingTimeInterval(min(30, max(3, Double(frames) * 0.15)))
        if scanPausedUntil == nil {
            central.stopScan()
            scanPauseStartedAt = Date()
            // Les connexions sortantes en attente occupent aussi la radio.
            for id in connecting {
                if let peripheral = outgoing[id]?.peripheral { central.cancelPeripheralConnection(peripheral) }
                outgoing[id] = nil
            }
            connecting.removeAll()
            MeshDiagnostics.shared.log("  ⏸ scan en pause pendant l'envoi (\(frames) morceaux)")
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.resumeScanIfDue() }
        }
        if (scanPausedUntil ?? .distantPast) < until { scanPausedUntil = until }
    }

    private func resumeScanIfDue() {
        guard let until = scanPausedUntil else { return }
        let busy = !notifyBacklog.isEmpty || outgoing.values.contains { !$0.pending.isEmpty }
        let started = scanPauseStartedAt ?? Date()
        if Date() < until || (busy && Date().timeIntervalSince(started) < 60) {
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.resumeScanIfDue() }
            return
        }
        scanPausedUntil = nil
        scanPauseStartedAt = nil
        MeshDiagnostics.shared.log("  ▶ scan repris")
        restartScanCycle()
    }

    // MARK: Surveillance de la file de notifications

    /// iOS oublie parfois de rappeler `peripheralManagerIsReady`, et un central
    /// mort (connexion pas encore expirée) bloque toute la file, qui est
    /// commune. Toutes les 2 s : on relance ; sans progrès depuis 8 s, on écarte
    /// le central en tête pendant 30 s.
    private func armNotifyWatchdog() {
        guard !watchdogArmed else { return }
        watchdogArmed = true
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self else { return }
            self.watchdogArmed = false
            guard !self.notifyBacklog.isEmpty else { return }
            self.flushNotifyBacklog()
            if let stuck = self.notifyBacklog.first?.central,
               Date().timeIntervalSince(self.backlogProgressAt) > 8 {
                let before = self.notifyBacklog.count
                self.notifyBacklog.removeAll { $0.central.identifier == stuck.identifier }
                self.mutedUntil[stuck.identifier] = Date().addingTimeInterval(30)
                MeshDiagnostics.shared.log("✗ lien entrant bloqué depuis 8 s : écarté 30 s (\(before - self.notifyBacklog.count) trames abandonnées)")
                self.backlogProgressAt = Date()
                self.flushNotifyBacklog()
            }
            if !self.notifyBacklog.isEmpty { self.armNotifyWatchdog() }
        }
    }

    /// Envoie les trames d'un paquet ; les fragments sont espacés comme dans bitchat.
    private func schedule(_ frames: [Data], spacingMs: Int, _ send: @escaping (Data) -> Void) {
        guard frames.count > 1 else { frames.first.map(send); return }
        for (i, frame) in frames.enumerated() {
            if i == 0 { send(frame); continue }
            queue.asyncAfter(deadline: .now() + .milliseconds(i * spacingMs)) { send(frame) }
        }
    }

    private func notify(_ packet: BitchatPacket, to central: CBCentral) {
        let frames = MeshFraming.frames(for: packet, linkLimit: central.maximumUpdateValueLength)
        if frames.count > 20 {
            MeshDiagnostics.shared.log("  ⇢ \(frames.count) fragments sur lien entrant (max \(min(central.maximumUpdateValueLength, MeshFraming.maxFrameBytes)) o)")
        }
        warnIfAnnounceFragmented(packet, frames: frames.count, limit: central.maximumUpdateValueLength)
        pauseScanForTrain(frames: frames.count)
        if frames.count > 20 { burstSent = 0; burstDropped = 0; burstPeakBacklog = 0 }
        schedule(frames, spacingMs: MeshFraming.fragmentSpacingMs(for: packet)) { [weak self] frame in
            guard let self = self, let characteristic = self.localCharacteristic,
                  self.subscribed[central.identifier] != nil,
                  (self.mutedUntil[central.identifier] ?? .distantPast) <= Date() else {
                self?.burstDropped += 1
                return
            }
            if !self.notifyBacklog.isEmpty
                || !self.peripheralManager.updateValue(frame, for: characteristic, onSubscribedCentrals: [central]) {
                if self.notifyBacklog.isEmpty { self.backlogProgressAt = Date() }
                self.notifyBacklog.append((frame, central))
                self.armNotifyWatchdog()
                self.burstPeakBacklog = max(self.burstPeakBacklog, self.notifyBacklog.count)
            } else {
                self.burstSent += 1
            }
        }
        if frames.count > 20 {
            let total = frames.count
            queue.asyncAfter(deadline: .now() + .milliseconds(total * MeshFraming.fragmentSpacingMs(for: packet) + 500)) { [weak self] in
                guard let self = self, self.notifyBacklog.isEmpty else { return }
                MeshDiagnostics.shared.log("  ⇢ rafale terminée : \(self.burstSent)/\(total) trames remises à iOS, \(self.burstDropped) perdues")
            }
        }
    }

    private var announceFragmentWarned = false

    /// L'officiel ne rattache un lien à un pair que sur une annonce arrivée
    /// d'un seul bloc. Fragmentée (pseudo trop long pour un lien de 182 o),
    /// le lien reste anonyme pour lui : à signaler.
    private func warnIfAnnounceFragmented(_ packet: BitchatPacket, frames: Int, limit: Int) {
        guard packet.type == MessageType.announce.rawValue, frames > 1, !announceFragmentWarned,
              packet.senderID == ownSenderID else { return }
        announceFragmentWarned = true
        MeshDiagnostics.shared.log("⚠ notre annonce dépasse \(limit) o et part en \(frames) morceaux : raccourcir le pseudo")
    }

    /// Notre identifiant (fixé par MeshService) pour ne signaler que nos annonces.
    var ownSenderID: Data?

    /// Envoie `packet` sur un seul lien. À appeler sur `queue`.
    func send(_ packet: BitchatPacket, to link: MeshLinkID) {
        for (id, out) in outgoing where Self.outgoingLinkID(id) == link {
            guard let characteristic = out.characteristic else { return }
            let limit = out.peripheral.maximumWriteValueLength(for: .withoutResponse)
            let frames = MeshFraming.frames(for: packet, linkLimit: limit)
            schedule(frames, spacingMs: MeshFraming.fragmentSpacingMs(for: packet)) { [weak self] frame in
                self?.write(frame, to: id, characteristic: characteristic)
            }
            return
        }
        for (id, central) in subscribed where Self.incomingLinkID(id) == link {
            notify(packet, to: central)
            return
        }
    }

    private func write(_ frame: Data, to id: UUID, characteristic: CBCharacteristic) {
        guard var link = outgoing[id] else { return }
        if link.pending.isEmpty && link.peripheral.canSendWriteWithoutResponse {
            link.peripheral.writeValue(frame, for: characteristic, type: .withoutResponse)
        } else if link.pending.count < Self.maxPendingWrites {
            link.pending.append(frame)
            outgoing[id] = link
        } else {
            // Une seule ligne par rafale : une trame perdue suffit à perdre tout le fichier.
            if !link.overflowLogged {
                MeshDiagnostics.shared.log("✗ file d'envoi pleine (\(Self.maxPendingWrites) trames) : trames abandonnées, le fichier n'arrivera pas")
                link.overflowLogged = true
                outgoing[id] = link
            }
        }
    }

    /// Assez pour le plus gros fichier (1 Mio en tranches de ~140 o) : avant,
    /// 512 trames, soit ~70 Ko, et un vocal plus long perdait sa fin.
    static let maxPendingWrites = 8192

    private func flushPending(for peripheral: CBPeripheral) {
        guard var link = outgoing[peripheral.identifier], let characteristic = link.characteristic else { return }
        while !link.pending.isEmpty && peripheral.canSendWriteWithoutResponse {
            peripheral.writeValue(link.pending.removeFirst(), for: characteristic, type: .withoutResponse)
        }
        if link.pending.isEmpty { link.overflowLogged = false }
        outgoing[peripheral.identifier] = link
    }

    private func flushNotifyBacklog() {
        guard let characteristic = localCharacteristic else { return }
        let hadBacklog = !notifyBacklog.isEmpty
        while let next = notifyBacklog.first {
            guard subscribed[next.central.identifier] != nil else {
                notifyBacklog.removeFirst()
                burstDropped += 1
                continue
            }
            guard peripheralManager.updateValue(next.data, for: characteristic,
                                                onSubscribedCentrals: [next.central]) else { return }
            notifyBacklog.removeFirst()
            backlogProgressAt = Date()
            burstSent += 1
        }
        if hadBacklog && burstPeakBacklog > 0 {
            MeshDiagnostics.shared.log("  ⇢ file vidée : \(burstSent) trames remises à iOS, \(burstDropped) perdues (attente max \(burstPeakBacklog))")
            burstPeakBacklog = 0
        }
    }

    static func outgoingLinkID(_ id: UUID) -> MeshLinkID { "p-" + id.uuidString }
    static func incomingLinkID(_ id: UUID) -> MeshLinkID { "c-" + id.uuidString }

    private func updateRadioState() {
        let states = [central?.state, peripheralManager?.state].compactMap { $0 }
        let newState: RadioState
        if states.contains(.unsupported) { newState = .unsupported }
        else if states.contains(.unauthorized) { newState = .unauthorized }
        else if states.contains(.poweredOff) { newState = .poweredOff }
        else if !states.isEmpty && states.allSatisfy({ $0 == .poweredOn }) { newState = .on }
        else { newState = .unknown }
        radioState = newState
        delegate?.transportStateDidChange(self)
    }
}

// MARK: - Rôle central

extension BLETransport: CBCentralManagerDelegate, CBPeripheralDelegate {

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        MeshDiagnostics.shared.log("↺ restauration Bluetooth : \(restored.count) lien(s) sortant(s)")
        for peripheral in restored {
            peripheral.delegate = self
            if peripheral.state == .connected {
                outgoing[peripheral.identifier] = OutgoingLink(peripheral: peripheral)
                peripheral.discoverServices([Self.serviceUUID])
            } else {
                // Avant : gardé dans `outgoing` sans caractéristique, ce
                // téléphone n'était plus jamais reconnecté. Le scan le retrouvera.
                central.cancelPeripheralConnection(peripheral)
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        updateRadioState()
        guard central.state == .poweredOn else {
            outgoing.removeAll(); connecting.removeAll()
            return
        }
        restartScanCycle()
    }

    /// Scan permanent, ou alterné (économie d'énergie). À appeler sur `queue`.
    private func restartScanCycle() {
        scanCycleGeneration += 1
        guard let central = central, central.state == .poweredOn else { return }
        central.stopScan()
        scanPhase(on: true, generation: scanCycleGeneration)
    }

    private func scanPhase(on: Bool, generation: Int) {
        guard generation == scanCycleGeneration, let central = central, central.state == .poweredOn else { return }
        if on, scanPausedUntil != nil { return }   // reprise par resumeScanIfDue
        if on {
            // Doublons autorisés au premier plan, comme l'officiel. Sans eux,
            // iOS ne signale chaque téléphone qu'une fois par scan : après la
            // fermeture d'un lien, il n'était plus jamais revu (aucun pair).
            // En arrière-plan, iOS les regroupe de toute façon.
            central.scanForPeripherals(withServices: [Self.serviceUUID],
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: !isInBackground])
            guard tuning.scanOnSeconds > 0, !isInBackground else { return }  // scan permanent
            queue.asyncAfter(deadline: .now() + tuning.scanOnSeconds) { [weak self] in
                self?.scanPhase(on: false, generation: generation)
            }
        } else {
            central.stopScan()
            queue.asyncAfter(deadline: .now() + tuning.scanOffSeconds) { [weak self] in
                self?.scanPhase(on: true, generation: generation)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let id = peripheral.identifier
        if seenPeripherals.insert(id).inserted {
            MeshDiagnostics.shared.log("◎ appareil bitchat repéré (signal \(RSSI.intValue) dBm)")
        }
        if let until = nonBitchatUntil[id], until > Date() { return }
        if let until = connectBackoffUntil[id], until > Date() { return }
        guard outgoing[id] == nil, !connecting.contains(id),
              outgoing.count + connecting.count < tuning.maxOutgoingLinks,
              RSSI.intValue > -95, RSSI.intValue != 127 else { return }
        if let last = lastConnectAttempt[id], Date().timeIntervalSince(last) < 2 { return }
        lastConnectAttempt[id] = Date()
        connecting.insert(id)
        outgoing[id] = OutgoingLink(peripheral: peripheral)
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        // Abandon si la connexion n'aboutit pas (marge pour les nouveaux essais de découverte).
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self = self, self.connecting.contains(id) else { return }
            let failures = self.connectTimeouts[id, default: 0] + 1
            self.connectTimeouts[id] = failures
            if failures >= 2 {
                self.connectBackoffUntil[id] = Date().addingTimeInterval(120)
                MeshDiagnostics.shared.log("✗ connexion sortante sans réponse (\(failures)×) : pause de 2 min pour ce téléphone")
            } else {
                MeshDiagnostics.shared.log("✗ connexion sortante abandonnée : pas abouti en 15 s")
            }
            self.connecting.remove(id)
            self.outgoing[id] = nil
            central.cancelPeripheralConnection(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MeshDiagnostics.shared.log("✗ connexion sortante échouée\(error.map { " (\($0.localizedDescription))" } ?? "")")
        connecting.remove(peripheral.identifier)
        outgoing[peripheral.identifier] = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MeshDiagnostics.shared.log("⇄ lien sortant fermé\(error.map { " (\($0.localizedDescription))" } ?? "")")
        connecting.remove(peripheral.identifier)
        outgoing[peripheral.identifier] = nil
        let link = Self.outgoingLinkID(peripheral.identifier)
        lastRx[link] = nil; linkPeer[link] = nil
        delegate?.transportStateDidChange(self)
        // En arrière-plan, iOS ne signale pas deux fois le même téléphone dans
        // un scan : on le relance pour pouvoir se reconnecter.
        if isInBackground { restartScanCycle() }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let id = peripheral.identifier
        if let error = error {
            // Comme l'officiel : nouvel essai après 0,5, 1 puis 2 s.
            let attempt = serviceDiscoveryRetries[id, default: 0] + 1
            if attempt <= 3 {
                serviceDiscoveryRetries[id] = attempt
                MeshDiagnostics.shared.log("⚠ lien sortant : découverte du service en erreur (\(error.localizedDescription)), essai \(attempt + 1)/4")
                queue.asyncAfter(deadline: .now() + 0.5 * pow(2, Double(attempt - 1))) {
                    guard peripheral.state == .connected else { return }
                    peripheral.discoverServices([Self.serviceUUID])
                }
                return
            }
            serviceDiscoveryRetries[id] = nil
            MeshDiagnostics.shared.log("✗ lien sortant : découverte du service impossible (\(error.localizedDescription))")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        serviceDiscoveryRetries[id] = nil
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            let found = (peripheral.services ?? []).map { $0.uuid.uuidString.prefix(8) }.joined(separator: ", ")
            if fullServiceDiscoveryTried.insert(id).inserted {
                // Le cache GATT d'un vieil iOS peut répondre à côté : liste complète une fois.
                MeshDiagnostics.shared.log("⚠ lien sortant : service bitchat absent (vus : \(found.isEmpty ? "aucun" : found)), recherche complète")
                peripheral.discoverServices(nil)
                return
            }
            fullServiceDiscoveryTried.remove(id)
            nonBitchatUntil[id] = Date().addingTimeInterval(120)
            MeshDiagnostics.shared.log("✗ appareil sans service bitchat (vus : \(found.isEmpty ? "aucun" : found)) : ignoré 2 min")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        fullServiceDiscoveryTried.remove(id)
        peripheral.discoverCharacteristics([Self.characteristicUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristic = service.characteristics?.first(where: { $0.uuid == Self.characteristicUUID }) else {
            MeshDiagnostics.shared.log("✗ lien sortant : caractéristique bitchat introuvable\(error.map { " (\($0.localizedDescription))" } ?? "")")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.setNotifyValue(true, for: characteristic)
        let id = peripheral.identifier
        connecting.remove(id)
        connectTimeouts[id] = nil
        connectBackoffUntil[id] = nil
        outgoing[id, default: OutgoingLink(peripheral: peripheral)].characteristic = characteristic
        MeshDiagnostics.shared.log("⇄ lien sortant ouvert (écriture max \(peripheral.maximumWriteValueLength(for: .withoutResponse)) o)")
        delegate?.transportStateDidChange(self)
        delegate?.transport(self, linkDidOpen: Self.outgoingLinkID(id))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        let link = Self.outgoingLinkID(peripheral.identifier)
        noteReceived(data, on: link)
        delegate?.transport(self, didReceive: data, from: link)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        flushPending(for: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        if invalidatedServices.contains(where: { $0.uuid == Self.serviceUUID }) {
            MeshDiagnostics.shared.log("⇄ lien sortant : l'autre téléphone a republié son service, on se reconnectera")
            central.cancelPeripheralConnection(peripheral)
        }
    }
}

// MARK: - Rôle périphérique

extension BLETransport: CBPeripheralManagerDelegate {

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        updateRadioState()
        guard peripheral.state == .poweredOn else {
            subscribed.removeAll(); notifyBacklog.removeAll(); localCharacteristic = nil
            return
        }
        let characteristic = CBMutableCharacteristic(
            type: Self.characteristicUUID,
            properties: [.notify, .write, .writeWithoutResponse, .read],
            value: nil,
            permissions: [.readable, .writeable])
        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [characteristic]
        localCharacteristic = characteristic
        peripheral.removeAllServices()
        peripheral.add(service)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { localCharacteristic = nil; return }
        // Pas de nom local diffusé, comme bitchat (vie privée).
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID]])
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        subscribed[central.identifier] = central
        MeshDiagnostics.shared.log("⇄ lien entrant ouvert (notification max \(central.maximumUpdateValueLength) o)")
        delegate?.transportStateDidChange(self)
        delegate?.transport(self, linkDidOpen: Self.incomingLinkID(central.identifier))
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscribed[central.identifier] = nil
        mutedUntil[central.identifier] = nil
        let link = Self.incomingLinkID(central.identifier)
        lastRx[link] = nil; linkPeer[link] = nil
        MeshDiagnostics.shared.log("⇄ lien entrant fermé")
        delegate?.transportStateDidChange(self)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            if let data = request.value, !data.isEmpty {
                let link = Self.incomingLinkID(request.central.identifier)
                noteReceived(data, on: link)
                delegate?.transport(self, didReceive: data, from: link)
            }
        }
        if let first = requests.first {
            peripheral.respond(to: first, withResult: .success)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        request.value = Data()
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flushNotifyBacklog()
    }
}
