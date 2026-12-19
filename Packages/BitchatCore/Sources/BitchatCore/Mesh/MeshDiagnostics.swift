//
// MeshDiagnostics.swift
// BitchatCore (RetroBitchat)
//
// Journal circulaire des événements du mesh (réception, rejets et leur
// raison, envois), affiché dans l'app pour comprendre un échec sur le terrain.
// Ne contient jamais le contenu des messages ni de clé privée.
//

import Foundation

public final class MeshDiagnostics {
    public static let shared = MeshDiagnostics()

    public struct Entry {
        public let date: Date
        public let text: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let capacity = 400
    public var onChange: (() -> Void)?

    public func log(_ text: String) {
        lock.lock()
        entries.append(Entry(date: Date(), text: text))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        lock.unlock()
        onChange?()
    }

    public var snapshot: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock(); entries.removeAll(); lock.unlock()
        onChange?()
    }

    static func typeName(_ raw: UInt8) -> String {
        switch MessageType(rawValue: raw) {
        case .announce?: return "announce"
        case .message?: return "message"
        case .leave?: return "leave"
        case .noiseHandshake?: return "handshake"
        case .noiseEncrypted?: return "chiffré"
        case .fragment?: return "fragment"
        case .requestSync?: return "sync"
        case .fileTransfer?: return "fichier"
        case .courierEnvelope?: return "courrier"
        case .voiceFrame?: return "voix en direct (non gérée)"
        default: return String(format: "0x%02X", raw)
        }
    }
}
