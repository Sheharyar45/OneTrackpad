import Foundation
import Network

let protocolVersion = 2
let bonjourType = "_onetrackpad._udp"

struct ScrollData: Equatable {
    var lineX = 0, lineY = 0
    var fixedX = 0.0, fixedY = 0.0
    var pointX = 0.0, pointY = 0.0
    var continuous = true
    var phase = 0, momentum = 0
}

enum Message: Equatable {
    // Trackpad Mac -> controlled Mac
    case enter(session: Int, edge: Edge, fraction: Double)
    case release(session: Int)
    case move(dx: Double, dy: Double)
    case button(number: Int, down: Bool, flags: UInt64)
    case scroll(ScrollData, flags: UInt64)
    case key(code: Int, down: Bool, flags: UInt64, isRepeat: Bool)
    case modifiers(code: Int, flags: UInt64)
    // Controlled Mac -> trackpad Mac
    case status(version: Int, ready: Bool)
    case leave(session: Int, fraction: Double)
}

extension Edge {
    var wireValue: UInt8 {
        switch self { case .left: return 0; case .right: return 1; case .top: return 2; case .bottom: return 3 }
    }
    init?(wireValue: UInt8) {
        guard let e = Edge.allCases.first(where: { $0.wireValue == wireValue }) else { return nil }
        self = e
    }
}

/// Conversion to and from the Rust core's event type. The byte format and its
/// checks live in core/src/input.rs. Movement is not an event: the core carries
/// it as a running total.
extension Message {
    var input: OtInput? {
        var i = OtInput()
        switch self {
        case .move: return nil
        case .enter(let session, let edge, let fraction):
            (i.kind, i.session, i.edge, i.fraction) = (1, UInt32(truncatingIfNeeded: session), edge.wireValue, fraction)
        case .release(let session):
            (i.kind, i.session) = (2, UInt32(truncatingIfNeeded: session))
        case .leave(let session, let fraction):
            (i.kind, i.session, i.fraction) = (3, UInt32(truncatingIfNeeded: session), fraction)
        case .button(let number, let down, let flags):
            (i.kind, i.number, i.down, i.flags) = (4, UInt8(clamping: number), down, flags)
        case .scroll(let s, let flags):
            (i.kind, i.line_x, i.line_y) = (5, Int32(clamping: s.lineX), Int32(clamping: s.lineY))
            (i.fixed_x, i.fixed_y, i.point_x, i.point_y) = (s.fixedX, s.fixedY, s.pointX, s.pointY)
            (i.continuous, i.phase, i.momentum, i.flags) = (s.continuous, UInt8(clamping: s.phase), UInt8(clamping: s.momentum), flags)
        case .key(let code, let down, let flags, let isRepeat):
            (i.kind, i.code, i.down, i.flags, i.repeat) = (6, UInt16(clamping: code), down, flags, isRepeat)
        case .modifiers(let code, let flags):
            (i.kind, i.code, i.flags) = (7, UInt16(clamping: code), flags)
        case .status(let version, let ready):
            (i.kind, i.version, i.ready) = (8, UInt16(clamping: version), ready)
        }
        return i
    }

    init?(_ i: OtInput) {
        switch i.kind {
        case 1:
            guard let edge = Edge(wireValue: i.edge) else { return nil }
            self = .enter(session: Int(i.session), edge: edge, fraction: i.fraction)
        case 2: self = .release(session: Int(i.session))
        case 3: self = .leave(session: Int(i.session), fraction: i.fraction)
        case 4: self = .button(number: Int(i.number), down: i.down, flags: i.flags)
        case 5:
            self = .scroll(ScrollData(lineX: Int(i.line_x), lineY: Int(i.line_y), fixedX: i.fixed_x, fixedY: i.fixed_y,
                                      pointX: i.point_x, pointY: i.point_y, continuous: i.continuous,
                                      phase: Int(i.phase), momentum: Int(i.momentum)), flags: i.flags)
        case 6: self = .key(code: Int(i.code), down: i.down, flags: i.flags, isRepeat: i.repeat)
        case 7: self = .modifiers(code: Int(i.code), flags: i.flags)
        case 8: self = .status(version: Int(i.version), ready: i.ready)
        default: return nil
        }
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

func datagramParameters() -> NWParameters {
    let p = NWParameters.udp
    p.serviceClass = .interactiveVideo
    return p
}

/// One encrypted connection. The Rust core decides what to send and when; this
/// moves its datagrams through Network.framework. Use from the main queue only,
/// which is also where all callbacks arrive.
final class Channel {
    enum Side { case connecting, listening }

    let connection: NWConnection
    private let side: Side
    private let secret: [UInt8]
    private var core: OpaquePointer?
    private(set) var isReady = false
    private(set) var isClosed = false
    private var pumping = false
    private var pumpAgain = false
    private var timer: DispatchSourceTimer?
    private var datagram = [UInt8](repeating: 0, count: Int(OT_MAX_DATAGRAM))
    var onReady: (() -> Void)?
    var onMessage: ((Message) -> Void)?
    var onClose: (() -> Void)?

    init(_ connection: NWConnection, _ side: Side, code: String) {
        self.connection = connection
        self.side = side
        secret = Array((PairingCode.normalize(code) ?? code).utf8)
    }

    deinit {
        timer?.cancel()
        if let core { ot_free(core) }
    }

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }

    /// Seconds since the other side was last heard from.
    var silence: TimeInterval { core.map { Double(ot_silence($0, Self.now())) / 1e6 } ?? 0 }
    /// Smoothed round trip in seconds, or 0 if not known yet.
    var roundTrip: TimeInterval { core.map { Double(ot_round_trip($0)) / 1e6 } ?? 0 }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                guard self.core == nil else { return }
                self.core = self.side == .connecting
                    ? ot_connect(self.secret, self.secret.count, Self.now())
                    : ot_listen(self.secret, self.secret.count)
                self.receive()
                self.pump()
            case .failed, .cancelled: self.close()
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if let self, !self.isReady { self.close() }
        }
    }

    func send(_ message: Message) {
        guard isReady, !isClosed, let core else { return }
        if case .move(let dx, let dy) = message {
            ot_motion(core, dx, dy)
        } else if var input = message.input {
            // Refused only if the value is invalid or thousands are unconfirmed,
            // in which case the link is about to time out anyway.
            _ = ot_send(core, &input)
        }
        pump()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        isReady = false
        timer?.cancel(); timer = nil
        if let core {
            ot_close(core)
            transmit(core)
        }
        // Give the goodbye a moment to leave before the socket goes away.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [connection] in connection.cancel() }
        let handler = onClose
        (onReady, onMessage, onClose) = (nil, nil, nil)
        handler?()
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.isClosed, let core = self.core else { return }
            if let data, !data.isEmpty {
                _ = data.withUnsafeBytes {
                    ot_handle(core, Self.now(), $0.bindMemory(to: UInt8.self).baseAddress, data.count)
                }
                self.pump()
            }
            if error != nil { self.close() } else if !self.isClosed { self.receive() }
        }
    }

    private func transmit(_ core: OpaquePointer) {
        while case let n = ot_poll_transmit(core, Self.now(), &datagram), n > 0 {
            connection.send(content: Data(datagram[0 ..< n]), completion: .idempotent)
        }
    }

    /// Sends what is due, delivers what has arrived and sets the next timer.
    /// Callbacks may send or close, so a nested call only asks for another turn.
    private func pump() {
        guard let core, !isClosed else { return }
        if pumping { pumpAgain = true; return }
        pumping = true
        defer { pumping = false }
        repeat {
            pumpAgain = false
            transmit(core)
            var event = OtEvent()
            while !isClosed, ot_poll_event(core, &event) {
                switch event.kind {
                case 1:
                    isReady = true
                    onReady?()
                case 2: onMessage?(.move(dx: event.dx, dy: event.dy))
                case 3: if let m = Message(event.input) { onMessage?(m) }
                default: close()
                }
            }
        } while pumpAgain && !isClosed
        if !isClosed { schedule(ot_next_timeout(core)) }
    }

    private func schedule(_ due: UInt64) {
        guard due != .max else { timer?.schedule(deadline: .distantFuture); return }
        if timer == nil {
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
            t.setEventHandler { [weak self] in self?.pump() }
            t.resume()
            timer = t
        }
        timer!.schedule(deadline: DispatchTime(uptimeNanoseconds: due * 1000), leeway: .microseconds(200))
    }
}
