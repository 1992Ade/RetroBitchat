//
// WebSocketClient.swift
// RetroBitchat
//
// Client WebSocket (texte) pour parler aux relais Nostr.
//   - iOS 13+ : URLSessionWebSocketTask (natif) ;
//   - iOS 12 : implémentation RFC 6455 minimale sur URLSessionStreamTask (TLS).
// Les deux exposent la même interface ; le choix se fait à l'exécution.
//

import Foundation

protocol WebSocketClient: AnyObject {
    var onOpen: (() -> Void)? { get set }
    var onText: ((String) -> Void)? { get set }
    var onClose: ((Error?) -> Void)? { get set }
    func connect()
    func send(_ text: String)
    func close()
}

enum WebSocketFactory {
    static func make(url: URL) -> WebSocketClient {
        if #available(iOS 13.0, *) {
            return NativeWebSocket(url: url)
        }
        return LegacyWebSocket(url: url)
    }
}

// MARK: - iOS 13+

@available(iOS 13.0, *)
final class NativeWebSocket: NSObject, WebSocketClient, URLSessionWebSocketDelegate {
    var onOpen: (() -> Void)?
    var onText: ((String) -> Void)?
    var onClose: ((Error?) -> Void)?

    private let url: URL
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private var closed = false

    init(url: URL) {
        self.url = url
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    func connect() {
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 512 * 1024
        self.task = task
        task.resume()
        receive()
    }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(.string(let text)): self.onText?(text); self.receive()
            case .success(.data(let data)):
                if let text = String(data: data, encoding: .utf8) { self.onText?(text) }
                self.receive()
            case .success: self.receive()
            case .failure(let error): self.finish(error)
            }
        }
    }

    func send(_ text: String) {
        task?.send(.string(text)) { [weak self] error in
            if let error = error { self?.finish(error) }
        }
    }

    func close() {
        task?.cancel(with: .goingAway, reason: nil)
        finish(nil)
    }

    private func finish(_ error: Error?) {
        guard !closed else { return }
        closed = true
        session.invalidateAndCancel()
        onClose?(error)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        onOpen?()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        finish(nil)
    }
}

// MARK: - iOS 12 : RFC 6455 sur un flux TLS

final class LegacyWebSocket: NSObject, WebSocketClient {
    var onOpen: (() -> Void)?
    var onText: ((String) -> Void)?
    var onClose: ((Error?) -> Void)?

    enum WSError: Error { case handshakeFailed, protocolError, tooLarge }

    private let url: URL
    private let session = URLSession(configuration: .default)
    private var stream: URLSessionStreamTask?
    private let queue = DispatchQueue(label: "retrobitchat.ws")
    private var buffer = Data()
    private var handshakeDone = false
    private var fragments = Data()
    private var closed = false
    private var key = ""
    static let maxMessage = 512 * 1024

    init(url: URL) { self.url = url }

    func connect() {
        guard let host = url.host else { finish(WSError.handshakeFailed); return }
        let secure = url.scheme == "wss"
        let port = url.port ?? (secure ? 443 : 80)
        let task = session.streamTask(withHostName: host, port: port)
        stream = task
        if secure { task.startSecureConnection() }
        task.resume()

        key = CCRandomBase64(16)
        var path = url.path.isEmpty ? "/" : url.path
        if let q = url.query { path += "?" + q }
        let request = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\nUser-Agent: RetroBitchat\r\n\r\n"
        task.write(Data(request.utf8), timeout: 15) { [weak self] error in
            if let error = error { self?.finish(error) } else { self?.readMore() }
        }
    }

    private func readMore() {
        stream?.readData(ofMinLength: 1, maxLength: 65536, timeout: 0) { [weak self] data, eof, error in
            guard let self = self else { return }
            self.queue.async {
                if let data = data { self.buffer.append(data) }
                if let error = error { self.finish(error); return }
                self.process()
                if eof { self.finish(nil); return }
                if !self.closed { self.readMore() }
            }
        }
    }

    private func process() {
        if !handshakeDone {
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }
            let header = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            buffer.removeSubrange(..<end.upperBound)
            guard header.hasPrefix("HTTP/1.1 101") else { finish(WSError.handshakeFailed); return }
            handshakeDone = true
            onOpen?()
        }
        while let frame = nextFrame() {
            switch frame.opcode {
            case 0x1, 0x0:  // texte, ou suite d'un message fragmenté
                fragments.append(frame.payload)
                guard fragments.count <= Self.maxMessage else { finish(WSError.tooLarge); return }
                if frame.fin {
                    if let text = String(data: fragments, encoding: .utf8) { onText?(text) }
                    fragments.removeAll()
                }
            case 0x2:
                if frame.fin { fragments.removeAll() }
            case 0x8: finish(nil); return
            case 0x9: sendFrame(opcode: 0xA, payload: frame.payload)  // ping → pong
            default: break
            }
        }
    }

    private func nextFrame() -> (fin: Bool, opcode: UInt8, payload: Data)? {
        let b = [UInt8](buffer.prefix(14))
        guard b.count >= 2 else { return nil }
        let fin = b[0] & 0x80 != 0
        let opcode = b[0] & 0x0F
        let masked = b[1] & 0x80 != 0
        var length = Int(b[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard b.count >= 4 else { return nil }
            length = Int(b[2]) << 8 | Int(b[3]); offset = 4
        } else if length == 127 {
            guard b.count >= 10 else { return nil }
            var l: UInt64 = 0
            for i in 2..<10 { l = l << 8 | UInt64(b[i]) }
            guard l <= UInt64(Self.maxMessage) else { finish(WSError.tooLarge); return nil }
            length = Int(l); offset = 10
        }
        let maskLen = masked ? 4 : 0
        guard buffer.count >= offset + maskLen + length else { return nil }
        let start = buffer.startIndex
        var payload = Data(buffer[(start + offset + maskLen)..<(start + offset + maskLen + length)])
        if masked {
            let mask = [UInt8](buffer[(start + offset)..<(start + offset + 4)])
            for i in 0..<payload.count { payload[payload.startIndex + i] ^= mask[i % 4] }
        }
        buffer.removeSubrange(start..<(start + offset + maskLen + length))
        return (fin, opcode, payload)
    }

    func send(_ text: String) {
        queue.async { self.sendFrame(opcode: 0x1, payload: Data(text.utf8)) }
    }

    private func sendFrame(opcode: UInt8, payload: Data) {
        guard handshakeDone, !closed, let stream = stream else { return }
        var frame = Data([0x80 | opcode])
        let n = payload.count
        if n < 126 { frame.append(0x80 | UInt8(n)) }
        else if n <= 0xFFFF { frame.append(0x80 | 126); frame.append(UInt8(n >> 8)); frame.append(UInt8(n & 0xFF)) }
        else {
            frame.append(0x80 | 127)
            for i in stride(from: 56, through: 0, by: -8) { frame.append(UInt8((UInt64(n) >> UInt64(i)) & 0xFF)) }
        }
        let mask = [UInt8](CCRandomData(4))   // le client doit masquer (RFC 6455)
        frame.append(contentsOf: mask)
        var masked = payload
        for i in 0..<masked.count { masked[masked.startIndex + i] ^= mask[i % 4] }
        frame.append(masked)
        stream.write(frame, timeout: 15) { [weak self] error in
            if let error = error { self?.queue.async { self?.finish(error) } }
        }
    }

    func close() {
        queue.async {
            self.sendFrame(opcode: 0x8, payload: Data([0x03, 0xE8]))
            self.finish(nil)
        }
    }

    private func finish(_ error: Error?) {
        guard !closed else { return }
        closed = true
        stream?.closeWrite(); stream?.closeRead(); stream?.cancel()
        session.invalidateAndCancel()
        onClose?(error)
    }
}

private func CCRandomData(_ count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
    return Data(bytes)
}

private func CCRandomBase64(_ count: Int) -> String { CCRandomData(count).base64EncodedString() }
