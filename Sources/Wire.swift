import CryptoKit
import Foundation
import Network

let protocolVersion = 1
let bonjourType = "_onetrackpad._tcp"

struct ScrollData: Codable, Equatable {
    var lineX = 0, lineY = 0
    var fixedX = 0.0, fixedY = 0.0
    var pointX = 0.0, pointY = 0.0
    var continuous = true
    var phase = 0, momentum = 0
}

enum Message: Codable, Equatable {
    // Trackpad Mac -> controlled Mac
    case enter(session: Int, edge: Edge, fraction: Double)
    case release(session: Int)
    case move(dx: Double, dy: Double)
    case button(number: Int, down: Bool, flags: UInt64)
    case scroll(ScrollData, flags: UInt64)
    case key(code: Int, down: Bool, flags: UInt64, isRepeat: Bool)
    case modifiers(code: Int, flags: UInt64)
    case ping
    // Controlled Mac -> trackpad Mac
    case status(version: Int, ready: Bool)
    case leave(session: Int, fraction: Double)
    case pong
}

/// Messages travel as a 2-byte big-endian length followed by JSON.
struct FrameDecoder {
    struct TooLarge: Error {}
    static let maxLength = 4096
    private var buffer = Data()

    static func encode(_ message: Message) throws -> Data {
        let body = try JSONEncoder().encode(message)
        guard body.count <= maxLength else { throw TooLarge() }
        return Data([UInt8(body.count >> 8), UInt8(body.count & 0xff)]) + body
    }

    mutating func append(_ data: Data) throws -> [Message] {
        buffer.append(data)
        var messages: [Message] = []
        while buffer.count >= 2 {
            let s = buffer.startIndex
            let length = Int(buffer[s]) << 8 | Int(buffer[s + 1])
            guard length <= Self.maxLength else { throw TooLarge() }
            guard buffer.count >= 2 + length else { break }
            messages.append(try JSONDecoder().decode(Message.self, from: buffer.subdata(in: s + 2 ..< s + 2 + length)))
            buffer = Data(buffer.dropFirst(2 + length))
        }
        return messages
    }
}

/// The pairing code is the only secret. It carries 80 random bits because it is
/// used directly to derive the TLS key, so it must resist offline guessing.
enum PairingCode {
    static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    static let length = 16

    static func generate() -> String {
        format(String((0 ..< length).map { _ in alphabet.randomElement()! }))
    }

    static func normalize(_ s: String) -> String? {
        let cleaned = s.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        return cleaned.count == length && cleaned.allSatisfy(alphabet.contains) ? cleaned : nil
    }

    static func format(_ s: String) -> String {
        let c = Array(s)
        return stride(from: 0, to: c.count, by: 4).map { String(c[$0 ..< min($0 + 4, c.count)]) }.joined(separator: "-")
    }
}

/// TCP + TLS 1.2 keyed by the pairing code: both sides must know it, and
/// everything after the handshake is encrypted.
func secureParameters(code: String) -> NWParameters {
    let key = HKDF<SHA256>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: Data((PairingCode.normalize(code) ?? code).utf8)),
        salt: Data("OneTrackpad".utf8), info: Data("tls-psk-v1".utf8), outputByteCount: 32)
    let psk = key.withUnsafeBytes { DispatchData(bytes: $0) }
    let identity = Data("onetrackpad".utf8).withUnsafeBytes { DispatchData(bytes: $0) }

    let tls = NWProtocolTLS.Options()
    let sec = tls.securityProtocolOptions
    sec_protocol_options_add_pre_shared_key(sec, psk as __DispatchData, identity as __DispatchData)
    sec_protocol_options_append_tls_ciphersuite(
        sec, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
    sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)

    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 5
    let parameters = NWParameters(tls: tls, tcp: tcp)
    parameters.serviceClass = .interactiveVideo
    return parameters
}

/// One encrypted connection. All callbacks arrive on the main queue.
final class Channel {
    let connection: NWConnection
    private(set) var isReady = false
    private var closed = false
    var isClosed: Bool { closed }
    private var decoder = FrameDecoder()
    var onReady: (() -> Void)?
    var onMessage: ((Message) -> Void)?
    var onClose: (() -> Void)?

    init(_ connection: NWConnection) { self.connection = connection }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.isReady = true
                self.onReady?()
                self.receive()
            case .failed, .cancelled, .waiting: self.close()
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if let self, !self.isReady { self.close() }
        }
    }

    func send(_ message: Message) {
        guard isReady, !closed, let data = try? FrameDecoder.encode(message) else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close() }
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        isReady = false
        connection.cancel()
        let handler = onClose
        (onReady, onMessage, onClose) = (nil, nil, nil)
        handler?()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, !self.closed else { return }
            if let data {
                do { for m in try self.decoder.append(data) { self.onMessage?(m) } } catch { return self.close() }
            }
            if done || error != nil { self.close() } else { self.receive() }
        }
    }
}
