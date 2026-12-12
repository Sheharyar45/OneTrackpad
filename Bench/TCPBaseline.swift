import CryptoKit
import Foundation
import Network

// The connection OneTrackpad used up to version 1.2: JSON messages over TCP and
// TLS. Kept only so the bench can compare against it.

enum TCPMessage: Codable {
    case move(dx: Double, dy: Double)
    case button(number: Int, down: Bool, flags: UInt64)
}

/// TCPMessages travel as a 2-byte big-endian length followed by JSON.
struct TCPFrames {
    struct TooLarge: Error {}
    static let maxLength = 4096
    private var buffer = Data()

    static func encode(_ message: TCPMessage) throws -> Data {
        let body = try JSONEncoder().encode(message)
        guard body.count <= maxLength else { throw TooLarge() }
        return Data([UInt8(body.count >> 8), UInt8(body.count & 0xff)]) + body
    }

    mutating func append(_ data: Data) throws -> [TCPMessage] {
        buffer.append(data)
        var messages: [TCPMessage] = []
        while buffer.count >= 2 {
            let s = buffer.startIndex
            let length = Int(buffer[s]) << 8 | Int(buffer[s + 1])
            guard length <= Self.maxLength else { throw TooLarge() }
            guard buffer.count >= 2 + length else { break }
            messages.append(try JSONDecoder().decode(TCPMessage.self, from: buffer.subdata(in: s + 2 ..< s + 2 + length)))
            buffer = Data(buffer.dropFirst(2 + length))
        }
        return messages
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
final class TCPChannel {
    let connection: NWConnection
    private(set) var isReady = false
    private var closed = false
    var isClosed: Bool { closed }
    private var decoder = TCPFrames()
    var onReady: (() -> Void)?
    var onMessage: ((TCPMessage) -> Void)?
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

    func send(_ message: TCPMessage) {
        guard isReady, !closed, let data = try? TCPFrames.encode(message) else { return }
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
