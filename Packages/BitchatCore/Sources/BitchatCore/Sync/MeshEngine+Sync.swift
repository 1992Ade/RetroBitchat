//
// MeshEngine+Sync.swift
// BitchatCore (RetroBitchat)
//
// Rattrapage des messages manqués (REQUEST_SYNC 0x21), compatible bitchat :
//   - on garde les annonces et messages publics récents (6 h) ;
//   - périodiquement, on envoie à nos voisins directs (TTL 0) un filtre GCS
//     de ce qu'on possède ;
//   - quand un voisin nous envoie le sien, on lui renvoie ce qui lui manque
//     (TTL 0, drapeau RSR), avec une limite de débit.
// Ainsi, un téléphone qui rouvre l'app récupère ce qui a circulé en son absence.
//

import Foundation

struct SyncStore {
    struct Entry {
        let packet: BitchatPacket
        let hash64: UInt64
    }

    static let messageCapacity = 1000
    static let fragmentCapacity = 600
    /// Fichiers publics gardés pour le rattrapage : nombre et volume bornés
    /// (mémoire d'un iPhone 5s).
    static let fileCapacity = 40
    static let fileByteBudget = 3 * 1024 * 1024
    static let messageMaxAge: TimeInterval = 6 * 3600
    static let defaultMaxAge: TimeInterval = 900
    static let maxFutureSkew: TimeInterval = 120

    private(set) var announces: [String: Entry] = [:]   // dernier announce par pair
    private(set) var messages: [String: Entry] = [:]
    private var messageOrder: [String] = []
    private(set) var fragments: [String: Entry] = [:]
    private var fragmentOrder: [String] = []
    private(set) var files: [String: Entry] = [:]
    private var fileOrder: [String] = []

    static func entry(for packet: BitchatPacket) -> (String, Entry) {
        let id = PacketIdUtil.computeId(packet)
        return (id.hexEncodedString(), Entry(packet: packet, hash64: GCSFilter.hash64(id)))
    }

    static func isFresh(_ packet: BitchatPacket, now: Date) -> Bool {
        let nowMs = UInt64(max(0, now.timeIntervalSince1970) * 1000)
        if packet.timestamp > nowMs, packet.timestamp - nowMs > UInt64(maxFutureSkew * 1000) { return false }
        let maxAge = packet.type == MessageType.message.rawValue ? messageMaxAge : defaultMaxAge
        let threshold = UInt64(maxAge * 1000)
        return nowMs < threshold || packet.timestamp >= nowMs - threshold
    }

    mutating func record(_ packet: BitchatPacket, now: Date) {
        guard Self.isFresh(packet, now: now) else { return }
        let isBroadcast = packet.recipientID.map { $0.allSatisfy { $0 == 0xFF } } ?? true
        guard isBroadcast else { return }
        switch MessageType(rawValue: packet.type) {
        case .announce?:
            announces[packet.senderID.hexEncodedString()] = Self.entry(for: packet).1
        case .message?:
            let (id, entry) = Self.entry(for: packet)
            insert(id, entry, into: &messages, order: &messageOrder, capacity: Self.messageCapacity)
        case .fileTransfer?:
            let (id, entry) = Self.entry(for: packet)
            insert(id, entry, into: &files, order: &fileOrder, capacity: Self.fileCapacity)
            // Budget en octets : on retire les plus anciens.
            while fileOrder.count > 1,
                  files.values.reduce(0, { $0 + $1.packet.payload.count }) > Self.fileByteBudget {
                files[fileOrder.removeFirst()] = nil
            }
        case .fragment?:
            let p = packet.payload
            guard p.count > 13, SyncTypeFlags.isGossipServedPayloadType(p[p.startIndex + 12]) else { return }
            let (id, entry) = Self.entry(for: packet)
            insert(id, entry, into: &fragments, order: &fragmentOrder, capacity: Self.fragmentCapacity)
        default:
            break
        }
    }

    private func insert(_ id: String, _ entry: Entry, into dict: inout [String: Entry],
                        order: inout [String], capacity: Int) {
        if dict[id] == nil { order.append(id) }
        dict[id] = entry
        if order.count > capacity {
            let overflow = order.count - capacity
            for old in order.prefix(overflow) { dict[old] = nil }
            order.removeFirst(overflow)
        }
    }

    func entries(for types: SyncTypeFlags, now: Date) -> [Entry] {
        var out: [Entry] = []
        if types.contains(.announce) { out += announces.values.filter { Self.isFresh($0.packet, now: now) } }
        if types.contains(.message) { out += messages.values.filter { Self.isFresh($0.packet, now: now) } }
        if types.contains(.fragment) { out += fragments.values.filter { Self.isFresh($0.packet, now: now) } }
        if types.contains(.fileTransfer) { out += files.values.filter { Self.isFresh($0.packet, now: now) } }
        return out
    }
}

extension MeshEngine {

    static let syncMessageInterval: TimeInterval = 15
    static let syncFragmentInterval: TimeInterval = 30
    static let syncFileInterval: TimeInterval = 60
    static let syncGCSMaxBytes = 400
    static let syncTargetFpr = 0.01
    static let syncResponseLimit = 8
    static let syncResponseWindow: TimeInterval = 30

    /// À appeler régulièrement (toutes les quelques secondes).
    public func syncTick(now: Date = Date()) {
        if now.timeIntervalSince(lastSyncRequest[0, default: .distantPast]) >= Self.syncMessageInterval {
            lastSyncRequest[0] = now
            sendSyncRequest(types: .publicMessages, now: now)
        }
        if now.timeIntervalSince(lastSyncRequest[1, default: .distantPast]) >= Self.syncFragmentInterval {
            lastSyncRequest[1] = now
            sendSyncRequest(types: .fragment, now: now)
        }
        if now.timeIntervalSince(lastSyncRequest[2, default: .distantPast]) >= Self.syncFileInterval {
            lastSyncRequest[2] = now
            sendSyncRequest(types: .fileTransfer, now: now)
        }
    }

    /// Demande immédiate, par exemple quand un nouveau voisin apparaît.
    public func requestSyncNow(now: Date = Date()) {
        lastSyncRequest[0] = now
        sendSyncRequest(types: .publicMessages, now: now)
    }

    /// Demande les fichiers publics manqués (photos, vocaux).
    public func requestFileSyncNow(now: Date = Date()) {
        lastSyncRequest[2] = now
        sendSyncRequest(types: .fileTransfer, now: now)
    }

    func buildSyncRequest(types: SyncTypeFlags, now: Date) -> RequestSyncPacket {
        let p = GCSFilter.deriveP(targetFpr: Self.syncTargetFpr)
        var candidates = syncStore.entries(for: types, now: now)
        candidates.sort { $0.packet.timestamp > $1.packet.timestamp }  // les plus récents d'abord
        let nMax = GCSFilter.estimateMaxElements(sizeBytes: Self.syncGCSMaxBytes, p: p)
        let cap = types == .fragment ? SyncStore.fragmentCapacity
            : types == .fileTransfer ? SyncStore.fileCapacity : SyncStore.messageCapacity
        let takeN = min(candidates.count, nMax, cap)
        guard takeN > 0 else { return RequestSyncPacket(p: p, m: 1, data: Data(), types: types) }
        let params = GCSFilter.buildFilter(precomputedHashes: candidates.prefix(takeN).map(\.hash64),
                                           maxBytes: Self.syncGCSMaxBytes, targetFpr: Self.syncTargetFpr)
        return RequestSyncPacket(p: params.p, m: params.m, data: params.data, types: types)
    }

    private func sendSyncRequest(types: SyncTypeFlags, now: Date) {
        guard directLinkCount > 0 else { return }
        let request = buildSyncRequest(types: types, now: now)
        let base = BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: identity.peerIDData,
            recipientID: nil,
            timestamp: UInt64(now.timeIntervalSince1970 * 1000),
            payload: request.encode(),
            signature: nil,
            ttl: 0)  // voisins directs seulement
        guard let signed = identity.sign(base) else { return }
        markSeen(Self.messageID(for: signed), now: now)
        delegate?.meshEngine(self, broadcast: signed, excluding: nil, delayMs: 0)
    }

    func handleSyncRequest(_ packet: BitchatPacket, from link: MeshLinkID, now: Date) {
        // Limite de débit par voisin.
        var history = (syncResponses[link] ?? []).filter { now.timeIntervalSince($0) < Self.syncResponseWindow }
        guard history.count < Self.syncResponseLimit else { return }
        history.append(now)
        syncResponses[link] = history

        guard let request = RequestSyncPacket.decode(from: packet.payload) else { return }
        let types = request.types ?? .publicMessages
        let sorted = GCSFilter.decodeToSortedSet(p: request.p, m: request.m, data: request.data)
        let fastMod = GCSFilter.FastMod(modulo: request.m)
        let fragmentFilter = RequestSyncPacket.decodeFragmentIdFilter(request.fragmentIdFilter)

        for entry in syncStore.entries(for: types, now: now) {
            if let since = request.sinceTimestamp, entry.packet.timestamp < since,
               entry.packet.type != MessageType.announce.rawValue { continue }
            if entry.packet.type == MessageType.fragment.rawValue, let filter = fragmentFilter,
               !filter.contains(Data(entry.packet.payload.prefix(8))) { continue }
            guard !GCSFilter.contains(sortedValues: sorted, candidate: fastMod.bucket(forHash64: entry.hash64)) else { continue }
            var response = entry.packet
            response.ttl = 0
            response.isRSR = true
            delegate?.meshEngine(self, send: response, to: link)
        }
    }
}
