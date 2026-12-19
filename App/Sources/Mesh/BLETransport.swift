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
        var pending: [Data] = []   // fragments (photos, vocaux)
        var urgent: [Data] = []    // trames isolées : messages, annonces, handshakes
    }
    private var outgoing: [UUID: OutgoingLink] = [:]
    private var connecting: Set<UUID> = []

    // Liens où l'on est périphérique : centraux abonnés.
    private var subscribed: [UUID: CBCentral] = [:]
    private var notifyBacklog: [(data: Data, central: CBCentral)] = []
    /// Trames isolées (messages, annonces) : servies avant les fragments.
    private var notifyUrgent: [(data: Data, central: CBCentral)] = []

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
            self.peripheralManager = CBPeripheralManager(delegate: self, queue: self.queue, options: [
                CBPeripheralManagerOptionRestoreIdentifierKey: "retrobitchat.peripheral",
            ])
        }
    }

    /// Nombre de liens actifs (à appeler sur `queue`).
    var linkCount: Int {
        outgoing.values.filter { $0.characteristic != nil }.count + subscribed.count
    }

    // MARK: - Envoi

    /// Envoie `packet` sur tous les liens sauf `excluding`. À appeler sur `queue`.
    func broadcast(_ packet: BitchatPacket, excluding: MeshLinkID?) {
        for (id, link) in outgoing {
            let linkID = Self.outgoingLinkID(id)
            guard linkID != excluding, let characteristic = link.characteristic else { continue }
            let limit = link.peripheral.maximumWriteValueLength(for: .withoutResponse)
            let frames = MeshFraming.frames(for: packet, linkLimit: limit)
            if frames.count > 20 {
                MeshDiagnostics.shared.log("  ⇢ \(frames.count) fragments sur lien sortant (max \(limit) o)")
            }
            schedule(frames, spacingMs: MeshFraming.fragmentSpacingMs(for: packet)) { [weak self] frame in
                self?.write(frame, to: id, characteristic: characteristic, bulk: frames.count > 1)
            }
        }
        for (id, central) in subscribed where Self.incomingLinkID(id) != excluding {
            notify(packet, to: central)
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
            MeshDiagnostics.shared.log("  ⇢ \(frames.count) fragments sur lien entrant (max \(central.maximumUpdateValueLength) o)")
        }
        schedule(frames, spacingMs: MeshFraming.fragmentSpacingMs(for: packet)) { [weak self] frame in
            guard let self = self, let characteristic = self.localCharacteristic,
                  self.subscribed[central.identifier] != nil else { return }
            let bulk = frames.count > 1
            if !self.notifyUrgent.isEmpty || (bulk && !self.notifyBacklog.isEmpty)
                || !self.peripheralManager.updateValue(frame, for: characteristic, onSubscribedCentrals: [central]) {
                if bulk {
                    if self.notifyBacklog.count < 2048 { self.notifyBacklog.append((frame, central)) }
                } else {
                    self.notifyUrgent.append((frame, central))
                }
            }
        }
    }

    /// Envoie `packet` sur un seul lien. À appeler sur `queue`.
    func send(_ packet: BitchatPacket, to link: MeshLinkID) {
        for (id, out) in outgoing where Self.outgoingLinkID(id) == link {
            guard let characteristic = out.characteristic else { return }
            let limit = out.peripheral.maximumWriteValueLength(for: .withoutResponse)
            let frames = MeshFraming.frames(for: packet, linkLimit: limit)
            schedule(frames, spacingMs: MeshFraming.fragmentSpacingMs(for: packet)) { [weak self] frame in
                self?.write(frame, to: id, characteristic: characteristic, bulk: frames.count > 1)
            }
            return
        }
        for (id, central) in subscribed where Self.incomingLinkID(id) == link {
            notify(packet, to: central)
            return
        }
    }

    private func write(_ frame: Data, to id: UUID, characteristic: CBCharacteristic, bulk: Bool = false) {
        guard var link = outgoing[id] else { return }
        if link.urgent.isEmpty && link.pending.isEmpty && link.peripheral.canSendWriteWithoutResponse {
            link.peripheral.writeValue(frame, for: characteristic, type: .withoutResponse)
        } else if !bulk {
            // Messages, annonces, handshakes : jamais derrière les fragments d'une photo.
            link.urgent.append(frame)
            outgoing[id] = link
        } else if link.pending.count < 2048 {
            link.pending.append(frame)
            outgoing[id] = link
        } else {
            MeshDiagnostics.shared.log("✗ file d'envoi pleine : fragment abandonné")
        }
    }

    private func flushPending(for peripheral: CBPeripheral) {
        guard var link = outgoing[peripheral.identifier], let characteristic = link.characteristic else { return }
        while peripheral.canSendWriteWithoutResponse {
            if !link.urgent.isEmpty {
                peripheral.writeValue(link.urgent.removeFirst(), for: characteristic, type: .withoutResponse)
            } else if !link.pending.isEmpty {
                peripheral.writeValue(link.pending.removeFirst(), for: characteristic, type: .withoutResponse)
            } else { break }
        }
        outgoing[peripheral.identifier] = link
    }

    private func flushNotifyBacklog() {
        guard let characteristic = localCharacteristic else { return }
        while let next = notifyUrgent.first {
            guard subscribed[next.central.identifier] != nil else { notifyUrgent.removeFirst(); continue }
            guard peripheralManager.updateValue(next.data, for: characteristic,
                                                onSubscribedCentrals: [next.central]) else { return }
            notifyUrgent.removeFirst()
        }
        while let next = notifyBacklog.first {
            guard subscribed[next.central.identifier] != nil else {
                notifyBacklog.removeFirst()
                continue
            }
            guard peripheralManager.updateValue(next.data, for: characteristic,
                                                onSubscribedCentrals: [next.central]) else { return }
            notifyBacklog.removeFirst()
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
            outgoing[peripheral.identifier] = OutgoingLink(peripheral: peripheral)
            if peripheral.state == .connected {
                peripheral.discoverServices([Self.serviceUUID])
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
        if on {
            central.scanForPeripherals(withServices: [Self.serviceUUID],
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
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
        guard outgoing[id] == nil, !connecting.contains(id),
              outgoing.count + connecting.count < tuning.maxOutgoingLinks,
              RSSI.intValue > -95, RSSI.intValue != 127 else { return }
        connecting.insert(id)
        outgoing[id] = OutgoingLink(peripheral: peripheral)
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        // Abandon si la connexion n'aboutit pas.
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self = self, self.connecting.contains(id) else { return }
            self.connecting.remove(id)
            self.outgoing[id] = nil
            central.cancelPeripheralConnection(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connecting.remove(peripheral.identifier)
        outgoing[peripheral.identifier] = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MeshDiagnostics.shared.log("⇄ lien sortant fermé\(error.map { " (\($0.localizedDescription))" } ?? "")")
        connecting.remove(peripheral.identifier)
        outgoing[peripheral.identifier] = nil
        delegate?.transportStateDidChange(self)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([Self.characteristicUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristic = service.characteristics?.first(where: { $0.uuid == Self.characteristicUUID }) else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.setNotifyValue(true, for: characteristic)
        let id = peripheral.identifier
        connecting.remove(id)
        outgoing[id, default: OutgoingLink(peripheral: peripheral)].characteristic = characteristic
        MeshDiagnostics.shared.log("⇄ lien sortant ouvert (écriture max \(peripheral.maximumWriteValueLength(for: .withoutResponse)) o)")
        delegate?.transportStateDidChange(self)
        delegate?.transport(self, linkDidOpen: Self.outgoingLinkID(id))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        delegate?.transport(self, didReceive: data, from: Self.outgoingLinkID(peripheral.identifier))
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        flushPending(for: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        if invalidatedServices.contains(where: { $0.uuid == Self.serviceUUID }) {
            central.cancelPeripheralConnection(peripheral)
        }
    }
}

// MARK: - Rôle périphérique

extension BLETransport: CBPeripheralManagerDelegate {

    func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] ?? []
        if let service = services.first(where: { $0.uuid == Self.serviceUUID }),
           let characteristic = service.characteristics?.first(where: { $0.uuid == Self.characteristicUUID }) as? CBMutableCharacteristic {
            localCharacteristic = characteristic
            for central in characteristic.subscribedCentrals ?? [] { subscribed[central.identifier] = central }
            MeshDiagnostics.shared.log("↺ restauration du service : \(subscribed.count) abonné(s)")
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        updateRadioState()
        guard peripheral.state == .poweredOn else {
            subscribed.removeAll(); notifyBacklog.removeAll(); notifyUrgent.removeAll(); localCharacteristic = nil
            return
        }
        if localCharacteristic != nil {
            // Service restauré : il suffit de reprendre l'annonce radio.
            if !peripheral.isAdvertising {
                peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID]])
            }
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
        delegate?.transportStateDidChange(self)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            if let data = request.value, !data.isEmpty {
                delegate?.transport(self, didReceive: data,
                                    from: Self.incomingLinkID(request.central.identifier))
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
