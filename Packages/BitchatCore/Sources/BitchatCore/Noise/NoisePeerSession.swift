//
// NoisePeerSession.swift
// BitchatCore (RetroBitchat)
//
// Une session Noise XX avec un pair : poignée de main puis chiffrement de
// transport (nonce extrait, comme bitchat, pour tolérer le désordre du mesh).
// Version compacte de NoiseSession (bitchat) ; pas thread-safe, l'appelant
// sérialise.
//

import Foundation

/// Trousseau factice : la poignée de main n'en a besoin que pour effacer des
/// buffers ; les clés à long terme sont gardées par l'app.
struct EphemeralKeychain: KeychainManagerProtocol {
    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool { false }
    func getIdentityKey(forKey key: String) -> Data? { nil }
    func deleteIdentityKey(forKey key: String) -> Bool { true }
    func deleteAllKeychainData() -> Bool { true }
    func secureClear(_ data: inout Data) {
        if !data.isEmpty { data.resetBytes(in: 0..<data.count) }
        data = Data()
    }
    func verifyIdentityKeyExists() -> Bool { false }
    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult { .itemNotFound }
    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult { .accessDenied }
    func save(key: String, data: Data, service: String, accessible: CFString?) {}
    func load(key: String, service: String) -> Data? { nil }
    func delete(key: String, service: String) {}
    func deleteAll(service: String) {}
}

final class NoisePeerSession {
    enum Role { case initiator, responder }

    enum State {
        case handshaking(NoiseHandshakeState, Role)
        case established(send: NoiseCipherState, receive: NoiseCipherState, remoteStatic: Data)
    }

    static let handshakeTimeout: TimeInterval = 20
    static let sessionLifetime: TimeInterval = 24 * 3600
    static let maxMessagesPerSession: UInt64 = 1_000_000

    private(set) var state: State
    let startedAt: Date
    private(set) var messageCount: UInt64 = 0
    /// Réponses « état authentifié » déjà envoyées dans cette session (anti-boucle).
    var peerStateReplies = 0
    /// L'état authentifié du pair a été reçu et vérifié dans cette session.
    var peerStateVerified = false

    private init(state: State, now: Date) {
        self.state = state
        self.startedAt = now
    }

    var isEstablished: Bool {
        if case .established = state { return true }
        return false
    }

    var isInitiatorHandshake: Bool {
        if case .handshaking(_, .initiator) = state { return true }
        return false
    }

    var remoteStaticKey: Data? {
        if case .established(_, _, let key) = state { return key }
        return nil
    }

    func isStale(now: Date) -> Bool {
        switch state {
        case .handshaking: return now.timeIntervalSince(startedAt) > Self.handshakeTimeout
        case .established:
            return now.timeIntervalSince(startedAt) > Self.sessionLifetime
                || messageCount >= Self.maxMessagesPerSession
        }
    }

    // MARK: - Poignée de main

    /// Démarre en initiateur. Renvoie le message 1 (-> e).
    static func initiate(localStatic: X25519PrivateKey, now: Date) throws -> (NoisePeerSession, Data) {
        let hs = NoiseHandshakeState(role: .initiator, pattern: .XX,
                                     keychain: EphemeralKeychain(), localStaticKey: localStatic)
        let message = try hs.writeMessage()
        return (NoisePeerSession(state: .handshaking(hs, .initiator), now: now), message)
    }

    /// Répond à un message 1. Renvoie le message 2 (<- e, ee, s, es).
    static func respond(to message1: Data, localStatic: X25519PrivateKey, now: Date) throws -> (NoisePeerSession, Data) {
        let hs = NoiseHandshakeState(role: .responder, pattern: .XX,
                                     keychain: EphemeralKeychain(), localStaticKey: localStatic)
        _ = try hs.readMessage(message1)
        let message2 = try hs.writeMessage()
        return (NoisePeerSession(state: .handshaking(hs, .responder), now: now), message2)
    }

    /// Suite de la poignée de main. Renvoie le message à envoyer s'il y en a un.
    func continueHandshake(with message: Data) throws -> Data? {
        guard case .handshaking(let hs, let role) = state else { return nil }
        _ = try hs.readMessage(message)
        var reply: Data?
        if role == .initiator && !hs.isHandshakeComplete() {
            reply = try hs.writeMessage()  // message 3 (-> s, se)
        }
        if hs.isHandshakeComplete() {
            guard let remote = hs.getRemoteStaticPublicKey() else { throw NoiseCryptoError.invalidKeyLength }
            let (send, receive, _) = try hs.getTransportCiphers(useExtractedNonce: true)
            state = .established(send: send, receive: receive, remoteStatic: remote.rawRepresentation)
        }
        return reply
    }

    // MARK: - Transport

    func encrypt(_ plaintext: Data) throws -> Data {
        guard case .established(let send, _, _) = state else { throw NoiseCryptoError.authenticationFailure }
        let out = try send.encrypt(plaintext: plaintext)
        messageCount += 1
        return out
    }

    func decrypt(_ ciphertext: Data) throws -> Data {
        guard case .established(_, let receive, _) = state else { throw NoiseCryptoError.authenticationFailure }
        return try receive.decrypt(ciphertext: ciphertext)
    }
}
