import Foundation
import Network

// Measures how long input takes to reach the other end, using the app's own
// networking code (Sources/Wire.swift) with both ends on this Mac.
//   bench selftest
//   bench probe <port>                         delay and loss of the link itself
//   bench run <label> <seconds> <port> [file]  measure, optionally saving JSON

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

/// Steady movement at trackpad speed, with a click or release every quarter second.
func run(label: String, seconds: Double, port: UInt16) -> RunReport {
    let link = probe(port: port, count: 3000)
    let code = PairingCode.generate(), rate = 120.0, total = Int(seconds * rate)
    guard let listener = try? NWListener(using: secureParameters(code: code), on: NWEndpoint.Port(rawValue: port)!)
    else { die("TCP port \(port) is busy") }
    var server: Channel?
    var movesIn: [(time: Double, upTo: Int)] = [], clicksIn: [(time: Double, upTo: Int)] = []
    var movesOut: [Double] = [], clicksOut: [Double] = []
    listener.newConnectionHandler = { c in
        server = Channel(c)
        server!.onMessage = { m in
            switch m {
            case .move: movesIn.append((now(), movesIn.count))
            case .button: clicksIn.append((now(), clicksIn.count))
            default: break
            }
        }
        server!.start()
    }
    listener.start(queue: .main)
    spin(3) { listener.state == .ready }
    let client = Channel(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: secureParameters(code: code)))
    client.start()
    spin(6) { client.isReady && server?.isReady == true }
    guard client.isReady else { die("could not connect") }
    let t = repeating(1 / rate) {
        guard movesOut.count < total else { return }
        movesOut.append(now())
        client.send(.move(dx: 3, dy: -1))
        if movesOut.count % 30 == 0 {
            clicksOut.append(now())
            client.send(.button(number: 0, down: clicksOut.count % 2 == 1, flags: 0))
        }
    }
    spin(seconds * 1.5 + 5) { movesOut.count == total }
    spin(5) { movesIn.count == total && clicksIn.count == clicksOut.count }
    t.cancel(); client.close(); server?.close(); listener.cancel()
    let actual = Double(movesOut.count - 1) / (movesOut.last! - movesOut.first!)
    return RunReport(label: label, transport: "tcp-tls", date: ISO8601DateFormatter().string(from: Date()),
                     seconds: seconds, movesPerSecond: actual, link: link,
                     movement: LagReport(sent: movesOut, arrivals: movesIn),
                     clicks: LagReport(sent: clicksOut, arrivals: clicksIn, countFreezes: false))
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
    guard a.count >= 5, let seconds = Double(a[3]), seconds > 0, let port = UInt16(a[4]) else { die("usage: bench run <label> <seconds> <port> [file]") }
    let r = run(label: a[2], seconds: seconds, port: port), m = r.movement
    print(String(format: "%@: link %.1f ms round trip, %.1f%% loss | movement p50 %.1f  p95 %.1f  p99 %.1f  p99.9 %.1f  max %.1f ms | freezes %d (longest %.0f ms) | clicks p50 %.1f  p99 %.1f  max %.1f ms | missing %d",
                 r.label, r.link.roundTripMedian, r.link.lossPercent, m.p50, m.p95, m.p99, m.p999, m.max, m.freezes, m.longestFreeze,
                 r.clicks.p50, r.clicks.p99, r.clicks.max, m.missing + r.clicks.missing))
    if a.count > 5 {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        try! e.encode(r).write(to: URL(fileURLWithPath: a[5]))
    }
default: die("usage: bench selftest | probe <port> | run <label> <seconds> <port> [file]")
}
