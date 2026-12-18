//
// NostrKind.swift
// BitchatCore (RetroBitchat)
//
// Types d'événements Nostr utilisés par bitchat, et limites d'entrée.
//

import Foundation

public enum NostrKind: Int {
    case metadata = 0
    case textNote = 1
    case seal = 13            // NIP-17
    case dm = 14              // NIP-17 (rumeur, jamais signée)
    case giftWrap = 1059      // NIP-59
    case ephemeralEvent = 20000     // message de canal géolocalisé
    case geohashPresence = 20001    // présence dans un canal géolocalisé
    case dmRelayList = 10050
}

enum NostrLimits {
    static let maxEventTags = 64
    static let maxEventTagValues = 8
    static let maxEventTagValueBytes = 1024
}
