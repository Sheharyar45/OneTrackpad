import Foundation
import Network

// Measures how long input takes to reach the other end, with both ends on
// this Mac. "tcp" is the connection used up to version 1.2, "udp" the current one.
//   bench selftest
//   bench probe <port>                         delay and loss of the link itself
//   bench run <tcp|udp> <label> <seconds> <port> [file]
//                                              measure, optionally saving JSON

func now() -> Double { ProcessInfo.processInfo.systemUptime }
func spin(_ seconds: Double, until done: () -> Bool = { false }) {
    let end = now() + seconds
    while now() < end, !done() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }
}
func die(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }
func repeating(_ interval: Double, _ body: @escaping () -> Void) -> DispatchSourceTimer {
    let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
    t.schedule(deadline: .now(), repeating: interval, leeway: .nanoseconds(0))
    t.setEventHandler(handler: body)
    t.resume()
    return t
}

/// Sends plain UDP packets there and back, to check the link really has the
/// delay and loss a test asked for. Loss is counted one way.
func probe(port: UInt16, count: Int) -> LinkReport {
    var report = LinkReport(), sentAt = [Double](repeating: 0, count: count), trips: [Double] = []
    let p = NWEndpoint.Port(rawValue: port)!
    let parameters = NWParameters.udp
    parameters.allowLocalEndpointReuse = true
    guard let listener = try? NWListener(using: parameters, on: p) else { die("UDP port \(port) is busy") }
    var kept: [NWConnection] = []
    listener.newConnectionHandler = { c in
        kept.append(c)
        func next() { c.receiveMessage { d, _, _, e in
            if let d, !d.isEmpty { report.received += 1; c.send(content: d, completion: .idempotent) }
            if e == nil { next() }
        } }
        c.start(queue: .main); next()
    }
    listener.start(queue: .main)
    spin(3) { listener.state == .ready }
    let client = NWConnection(host: "127.0.0.1", port: p, using: .udp)
    func next() { client.receiveMessage { d, _, _, e in
        if let d, d.count == 4 {
            let i = Int(d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            if i < count { trips.append((now() - sentAt[i]) * 1000) }
        }
        if e == nil { next() }
    } }
    client.start(queue: .main); next()
    spin(3) { client.state == .ready }
    let t = repeating(0.002) {
        guard report.sent < count else { return }
        var i = UInt32(report.sent)
        sentAt[report.sent] = now()
        report.sent += 1
        client.send(content: Data(bytes: &i, count: 4), completion: .idempotent)
    }
    spin(Double(count) * 0.002 + 5) { report.sent == count }
    spin(0.5)
    t.cancel(); client.cancel(); kept.forEach { $0.cancel() }; listener.cancel()
    trips.sort()
    report.roundTripMedian = trips.isEmpty ? .nan : trips[trips.count / 2]
    return report
}

/// Where a transport under test reports what reached the far end.
final class Arrivals {
    var moves: [(time: Double, upTo: Int)] = [], clicks: [(time: Double, upTo: Int)] = []
    var moved = 0
    func move(_ n: Int) { moved += n; moves.append((now(), moved - 1)) }
    func click() { clicks.append((now(), clicks.count)) }
}

protocol Transport {
    var isReady: Bool { get }
    func move()
    func click(down: Bool)
    func stop()
}

/// The app's connection up to version 1.2.
final class TCPTransport: Transport {
    private var server: TCPChannel?
    private let client: TCPChannel, listener: NWListener
    var isReady: Bool { client.isReady && server?.isReady == true }

    init(port: NWEndpoint.Port, into arrivals: Arrivals) {
        let code = PairingCode.generate()
        guard let l = try? NWListener(using: secureParameters(code: code), on: port) else { die("TCP port \(port) is busy") }
        listener = l
        client = TCPChannel(NWConnection(host: "127.0.0.1", port: port, using: secureParameters(code: code)))
        l.newConnectionHandler = { [weak self] c in
            let s = TCPChannel(c)
            self?.server = s
            s.onMessage = { m in
                switch m {
                case .move: arrivals.move(1)
                case .button: arrivals.click()
                default: break
                }
            }
            s.start()
        }
        l.start(queue: .main)
        spin(3) { l.state == .ready }
        client.start()
    }
    func move() { client.send(.move(dx: 1, dy: 0)) }
    func click(down: Bool) { client.send(.button(number: 0, down: down, flags: 0)) }
    func stop() { client.close(); server?.close(); listener.cancel() }
}

/// The app's connection now: the Channel in Sources/Wire.swift and the Rust core.
final class UDPTransport: Transport {
    private var server: Channel?
    private let client: Channel, listener: NWListener
    var isReady: Bool { client.isReady && server?.isReady == true }

    init(port: NWEndpoint.Port, into arrivals: Arrivals) {
        let code = PairingCode.generate(), p = datagramParameters()
        p.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: p, on: port) else { die("UDP port \(port) is busy") }
        listener = l
        client = Channel(NWConnection(host: "127.0.0.1", port: port, using: datagramParameters()), .connecting, code: code)
        l.newConnectionHandler = { [weak self] c in
            let s = Channel(c, .listening, code: code)
            self?.server = s
            s.onMessage = { m in
                switch m {
                case .move(let dx, _): arrivals.move(Int(dx.rounded()))
                case .button: arrivals.click()
                default: break
                }
            }
            s.start()
        }
        l.start(queue: .main)
        spin(3) { l.state == .ready }
        client.start()
    }
    func move() { client.send(.move(dx: 1, dy: 0)) }
    func click(down: Bool) { client.send(.button(number: 0, down: down, flags: 0)) }
    func stop() { client.close(); server?.close(); listener.cancel() }
}

/// Steady movement at trackpad speed, with a click or release every quarter second.
func run(_ transport: String, label: String, seconds: Double, port: UInt16) -> RunReport {
    let link = probe(port: port, count: 3000)
    let rate = 120.0, total = Int(seconds * rate), p = NWEndpoint.Port(rawValue: port)!
    let arrivals = Arrivals()
    let t: Transport = transport == "udp" ? UDPTransport(port: p, into: arrivals) : TCPTransport(port: p, into: arrivals)
    spin(6) { t.isReady }
    guard t.isReady else { die("could not connect over \(transport)") }
    var moves: [Double] = [], clicks: [Double] = []
    let timer = repeating(1 / rate) {
        guard moves.count < total else { return }
        moves.append(now())
        t.move()
        if moves.count % 30 == 0 {
            clicks.append(now())
            t.click(down: clicks.count % 2 == 1)
        }
    }
    spin(seconds * 1.5 + 5) { moves.count == total }
    spin(5) { arrivals.moved == total && arrivals.clicks.count == clicks.count }
    timer.cancel(); t.stop(); spin(0.2)
    return RunReport(label: label, transport: transport == "udp" ? "udp-rust" : "tcp-tls", date: ISO8601DateFormatter().string(from: Date()),
                     seconds: seconds, movesPerSecond: Double(moves.count - 1) / (moves.last! - moves.first!), link: link,
                     movement: LagReport(sent: moves, arrivals: arrivals.moves),
                     clicks: LagReport(sent: clicks, arrivals: arrivals.clicks, countFreezes: false))
}

func selftest() {
    var bad = 0
    func check(_ ok: Bool, _ s: String) { print(ok ? "  ok    \(s)" : "  FAIL  \(s)"); if !ok { bad += 1 } }
    let sent = (0 ..< 100).map { Double($0) * 0.01 }
    let steady = LagReport(sent: sent, arrivals: sent.enumerated().map { ($1 + 0.005, $0) })
    check(abs(steady.p50 - 5) < 0.01 && abs(steady.max - 5) < 0.01 && steady.freezes == 0, "steady 5 ms link")
    // In-order delivery: packet 50 is 100 ms late and everything behind it waits.
    let stalled = LagReport(sent: sent, arrivals: sent.enumerated().map { i, t in (i < 50 ? t + 0.005 : max(t + 0.005, 0.605), i) })
    check(abs(stalled.max - 105) < 0.01 && stalled.freezes == 1 && abs(stalled.longestFreeze - 110) < 0.01, "one stall is seen as one freeze")
    // Skipping ahead: packet 50 never arrives, but 51 covers it 10 ms later.
    let skipped = LagReport(sent: sent, arrivals: sent.enumerated().filter { $0.offset != 50 }.map { ($1 + 0.005, $0) })
    check(abs(skipped.max - 15) < 0.01 && skipped.missing == 0 && skipped.freezes == 0, "a loss covered by the next packet costs one interval")
    let late = LagReport(sent: sent, arrivals: [(0.2, 10), (0.21, 5), (2, 98)])
    check(late.samples == 99 && late.missing == 1, "old packets are ignored and missing ones counted")
    exit(bad == 0 ? 0 : 1)
}

let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Measuring delay")
let a = CommandLine.arguments
switch a.dropFirst().first {
case "selftest": selftest()
case "probe":
    guard a.count == 3, let port = UInt16(a[2]) else { die("usage: bench probe <port>") }
    let r = probe(port: port, count: 1500)
    print(String(format: "%.2f %.2f", r.roundTripMedian, r.lossPercent))
case "run":
    guard a.count >= 6, ["tcp", "udp"].contains(a[2]), let seconds = Double(a[4]), seconds > 0, let port = UInt16(a[5])
    else { die("usage: bench run <tcp|udp> <label> <seconds> <port> [file]") }
    let r = run(a[2], label: a[3], seconds: seconds, port: port), m = r.movement
    print(String(format: "%@ %@: link %.1f ms round trip, %.1f%% loss | movement p50 %.1f  p95 %.1f  p99 %.1f  p99.9 %.1f  max %.1f ms | freezes %d (longest %.0f ms) | clicks p50 %.1f  p99 %.1f  max %.1f ms | missing %d",
                 a[2], r.label, r.link.roundTripMedian, r.link.lossPercent, m.p50, m.p95, m.p99, m.p999, m.max, m.freezes, m.longestFreeze,
                 r.clicks.p50, r.clicks.p99, r.clicks.max, m.missing + r.clicks.missing))
    if a.count > 6 {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        try! e.encode(r).write(to: URL(fileURLWithPath: a[6]))
    }
default: die("usage: bench selftest | probe <port> | run <tcp|udp> <label> <seconds> <port> [file]")
}
