//
// RelayPolicy.swift
// BitchatCore (RetroBitchat)
//
// Règles de relais du mesh, reprises de RelayController (bitchat) pour que
// RetroBitchat inonde le réseau exactement comme les autres clients :
// TTL plafonné à 7, pas de relais à TTL ≤ 1, TTL réduit dans les zones
// denses, petit délai aléatoire pour désynchroniser les relais.
//

import Foundation

struct RelayDecision: Equatable {
    let shouldRelay: Bool
    let newTTL: UInt8
    let delayMs: Int
}

enum RelayPolicy {
    static let maxTTL: UInt8 = 7
    static let highDegreeThreshold = 6
    static let fragmentTTLCap: UInt8 = 7
    static let fragmentTTLCapDense: UInt8 = 5

    /// - Parameters:
    ///   - degree: nombre de liens directs actuels (densité locale).
    ///   - recipientIsSelf: paquet dirigé vers nous : on le consomme, on ne le relaie pas.
    static func decide(for packet: BitchatPacket, senderIsSelf: Bool, recipientIsSelf: Bool,
                       degree: Int) -> RelayDecision {
        let ttlCap = min(packet.ttl, maxTTL)
        let type = MessageType(rawValue: packet.type)
        let isDirected = packet.recipientID.map { !$0.allSatisfy { $0 == 0xFF } } ?? false

        if type == .requestSync || ttlCap <= 1 || senderIsSelf || recipientIsSelf {
            return RelayDecision(shouldRelay: false, newTTL: ttlCap, delayMs: 0)
        }

        // Poignées de main et trafic chiffré ou fragmenté dirigé : relais prioritaire.
        if type == .noiseHandshake
            || (isDirected && (type == .noiseEncrypted || type == .fragment)) {
            let range: ClosedRange<Int> = type == .noiseHandshake ? 10...35 : 20...60
            return RelayDecision(shouldRelay: true, newTTL: ttlCap &- 1, delayMs: Int.random(in: range))
        }

        if type == .fragment || type == .voiceFrame {
            let cap = degree >= highDegreeThreshold ? fragmentTTLCapDense : fragmentTTLCap
            let limit = min(ttlCap, cap)
            guard limit > 1 else { return RelayDecision(shouldRelay: false, newTTL: limit, delayMs: 0) }
            return RelayDecision(shouldRelay: true, newTTL: limit &- 1, delayMs: Int.random(in: 8...25))
        }

        // Diffusion : TTL adapté à la densité locale.
        let limit: UInt8
        if degree >= highDegreeThreshold {
            limit = max(2, min(ttlCap, 5))
        } else if degree <= 2 {
            limit = ttlCap
        } else {
            limit = max(2, min(ttlCap, type == .announce || type == .boardPost ? 7 : 6))
        }
        let delay: Int
        switch degree {
        case 0...2: delay = Int.random(in: 10...40)
        case 3...5: delay = Int.random(in: 60...150)
        case 6...9: delay = Int.random(in: 80...180)
        default: delay = Int.random(in: 100...220)
        }
        return RelayDecision(shouldRelay: true, newTTL: limit &- 1, delayMs: delay)
    }
}
