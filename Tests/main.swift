import AppKit
import Network

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ok    \(what)" : "  FAIL  \(what)")
    if !ok { failures += 1 }
}
func wait(_ seconds: Double, until done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if done() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return done()
}

/// Records input instead of performing it, so the tests never touch the real pointer.
final class Recorder: Injector {
    var canInject = true
    var log: [String] = []
    var at = CGPoint.zero
    var frames = [CGRect(x: 0, y: 0, width: 1000, height: 500)]
    func layout() -> DisplayLayout { DisplayLayout(frames: frames) }
    func pointerLocation() -> CGPoint? { at }
    func wake() {}
    func move(to p: CGPoint, dx: Double, dy: Double, dragging: Int?, flags: UInt64) {
        at = p; log.append("\(dragging == nil ? "move" : "drag") \(Int(p.x)),\(Int(p.y))")
    }
    func button(_ n: Int, down: Bool, at p: CGPoint, clicks: Int, flags: UInt64) { log.append("button\(n) \(down ? "down" : "up") x\(clicks)") }
    func scroll(_ s: ScrollData, at p: CGPoint, flags: UInt64) { log.append("scroll \(s.pointY)") }
    func key(code: Int, down: Bool, flags: UInt64, isRepeat: Bool) { log.append("key\(code) \(down ? "down" : "up")") }
    func modifiers(code: Int, flags: UInt64) { log.append("mod\(code) \(flags)") }
}

print("Geometry")
let one = DisplayLayout(frames: [CGRect(x: 0, y: 0, width: 1710, height: 1112)])
check(one.isAtOuterEdge(CGPoint(x: 1709.9, y: 500), .right), "right edge detected")
check(!one.isAtOuterEdge(CGPoint(x: 1600, y: 500), .right), "mid-screen is not an edge")
check(one.move(from: CGPoint(x: 1700, y: 5), dx: 50, dy: -50) == CGPoint(x: 1709, y: 0), "pointer stops at the corner")
let two = DisplayLayout(frames: [CGRect(x: 0, y: 0, width: 1000, height: 800), CGRect(x: 1000, y: 200, width: 1200, height: 900)])
check(!two.isAtOuterEdge(CGPoint(x: 999, y: 400), .right), "inner edge between two displays is not an exit")
check(two.isAtOuterEdge(CGPoint(x: 2199, y: 400), .right), "far edge of second display is an exit")
check(two.move(from: CGPoint(x: 990, y: 400), dx: 20, dy: 0) == CGPoint(x: 1010, y: 400), "pointer crosses between displays")
for e in Edge.allCases { for f in stride(from: 0.0, through: 1.0, by: 0.1) {
    let p = two.point(on: e, fraction: f)
    if !two.frames.contains(where: { $0.contains(p) }) { check(false, "entry point on-screen \(e) \(f)") }
} }
check(abs(one.fraction(of: one.point(on: .left, fraction: 0.4), along: .left) - 0.4) < 0.001, "height is preserved across an edge")

print("Edge push and clicks")
var push = EdgePush()
check(!push.register(outward: 10, atEdge: true, now: 0), "a light touch does not switch")
check(push.register(outward: 25, atEdge: true, now: 0.05), "a firm push does")
check(!push.register(outward: 20, atEdge: true, now: 1), "first of two slow touches")
check(!push.register(outward: 20, atEdge: true, now: 2), "slow touches do not add up")
var clicks = ClickCounter()
check(clicks.press(button: 0, at: .zero, now: 0, interval: 0.5) == 1 && clicks.press(button: 0, at: .zero, now: 0.2, interval: 0.5) == 2, "double click")
check(clicks.press(button: 0, at: CGPoint(x: 90, y: 0), now: 0.3, interval: 0.5) == 1, "click elsewhere starts over")

print("Messages")
let s = ScrollData(lineX: 1, lineY: -2, fixedX: 0.5, fixedY: -1.75, pointX: 4, pointY: -17, continuous: true, phase: 2, momentum: 0)
check(makeScrollEvent(s, source: nil).map(readScroll) == s, "trackpad scroll keeps every detail")
let code = PairingCode.generate()
let sample: [Message] = [
    .enter(session: 3, edge: .bottom, fraction: 0.25), .release(session: 4), .leave(session: 5, fraction: 1),
    .button(number: 2, down: true, flags: 1 << 40), .scroll(s, flags: 7), .key(code: 255, down: true, flags: 9, isRepeat: true),
    .modifiers(code: 56, flags: 131072), .status(version: 2, ready: true),
]
check(sample.allSatisfy { m in m.input.flatMap(Message.init) == m }, "every message converts to and from the Rust core")
check(Edge.allCases.allSatisfy { Edge(wireValue: $0.wireValue) == $0 }, "every edge too")
check(PairingCode.normalize(" " + code.lowercased() + "\n") == PairingCode.normalize(code), "code accepts lower case and spaces")
check(PairingCode.normalize("ABC") == nil, "short code rejected")

print("Encrypted link (both ends on this Mac)")
let rec = Recorder()
let receiver = Receiver(injector: rec, advertise: false)
receiver.start(code: code)
check(wait(5) { receiver.port != nil }, "controlled side listening")
let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: receiver.port!)!)

let intruder = Link()
intruder.start(code: PairingCode.generate(), direct: [endpoint])
_ = wait(3) { intruder.isConnected }
check(!intruder.isConnected && !receiver.isConnected, "wrong pairing code refused")
intruder.stop()
let plain = NWConnection(to: endpoint, using: .udp)
plain.start(queue: .main)
for kind: UInt8 in 0 ..< 5 { plain.send(content: Data([kind] + [UInt8](repeating: 1, count: 60)), completion: .idempotent) }
_ = wait(1) { receiver.isActive }
check(!receiver.isActive && rec.log.isEmpty, "unencrypted input ignored")
plain.cancel()

let link = Link()
var left: Double?
link.onMessage = { if case .leave(7, let f) = $0 { left = f } }
link.start(code: code, direct: [endpoint])
check(wait(5) { link.isUsable }, "right pairing code connects")
link.send(.move(dx: 5, dy: 5))
link.send(.enter(session: 7, edge: .left, fraction: 0.5))
check(wait(2) { receiver.isActive }, "pointer enters")
check(rec.log == ["move 0,250"], "enters at matching height; earlier input ignored")
rec.log = []
link.send(.move(dx: 100, dy: 10))
link.send(.button(number: 0, down: true, flags: 0))
link.send(.move(dx: -500, dy: 0))
link.send(.button(number: 0, down: false, flags: 0))
link.send(.scroll(s, flags: 0))
link.send(.key(code: 4, down: true, flags: 0, isRepeat: false))
link.send(.modifiers(code: 56, flags: 131072))
check(wait(2) { rec.log.count >= 7 }, "input arrives")
check(rec.log == ["move 100,260", "button0 down x1", "drag 0,260", "button0 up x1", "scroll -17.0", "key4 down", "mod56 131072"],
      "in order, and dragging to the edge does not switch Macs")
rec.log = []
link.send(.move(dx: -40, dy: 0))
check(wait(2) { left != nil }, "pushing back through the edge returns")
check(abs((left ?? 0) - 0.52) < 0.001, "returns at matching height")
check(rec.log.contains("key4 up") && rec.log.contains("mod56 0"), "held keys released on return")

link.send(.enter(session: 8, edge: .left, fraction: 0.5))
link.send(.button(number: 0, down: true, flags: 0))
check(wait(2) { rec.log.last == "button0 down x1" }, "entered again with button held")
link.stop()
check(wait(3) { !receiver.isConnected } && rec.log.last == "button0 up x1", "lost link releases the button")

link.start(code: code, direct: [endpoint])
check(wait(5) { link.isUsable }, "reconnects")
rec.canInject = false
check(wait(2) { !link.isUsable }, "missing permission on the other Mac is noticed")
rec.canInject = true
_ = wait(2) { link.isUsable }

var times: [Double] = []
link.send(.enter(session: 9, edge: .left, fraction: 0.5))
_ = wait(1) { receiver.isActive }
for _ in 0 ..< 200 {
    let n = rec.log.count, t = ProcessInfo.processInfo.systemUptime
    link.send(.move(dx: 1, dy: 0))
    while rec.log.count == n { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    times.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
}
times.sort()
print(String(format: "  info  added delay, excluding Wi-Fi: median %.2f ms, 99%% %.2f ms", times[100], times[198]))
receiver.stop()
check(wait(3) { !link.isConnected }, "trackpad side notices the other Mac quitting")
link.stop()

print("Trackpad to other Mac, whatever position macOS reports for the hidden pointer")
final class FakePointer: Pointer {
    var at = CGPoint.zero, pinned = false, hidden = false
    func warp(to p: CGPoint) { at = p }
    func setPinned(_ p: Bool) { pinned = p }
    func setHidden(_ h: Bool) { hidden = h }
}
func motion(_ p: CGPoint, _ dx: Int, _ dy: Int) -> CGEvent {
    let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)!
    e.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
    e.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
    return e
}
let edgePoint = CGPoint(x: 1709, y: 556)
var roaming = edgePoint
let models: [(String, (FakePointer, Int, Int) -> CGPoint)] = [
    ("stays where it was pinned", { p, _, _ in p.at }),
    ("stays at the crossing edge", { _, _, _ in edgePoint }),
    ("is the pin plus this one movement", { p, dx, dy in CGPoint(x: p.at.x + CGFloat(dx), y: p.at.y + CGFloat(dy)) }),
    ("keeps roaming", { _, dx, dy in roaming = one.move(from: roaming, dx: CGFloat(dx), dy: CGFloat(dy)); return roaming }),
]
for (name, location) in models {
    roaming = edgePoint
    let rec = Recorder(), r = Receiver(injector: rec, advertise: false), p = FakePointer()
    rec.frames = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
    r.start(code: code)
    _ = wait(5) { r.port != nil }
    let c = Controller(pointer: p, layout: one, capturesInput: false)
    c.start(code: code, direct: [.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: r.port!)!)])
    _ = wait(5) { c.link.isUsable }
    p.at = edgePoint
    _ = c.handle(.mouseMoved, motion(edgePoint, 20, 0))
    _ = c.handle(.mouseMoved, motion(edgePoint, 20, 0))
    _ = wait(2) { r.isActive }
    _ = wait(0.08) { false }
    let start = rec.at
    // 100 small steps right and down, at trackpad speed: 300 across, 100 down.
    for _ in 0 ..< 100 { _ = c.handle(.mouseMoved, motion(location(p, 3, 1), 3, 1)); _ = wait(0.008) { false } }
    _ = wait(0.2) { false }
    let moved = CGPoint(x: rec.at.x - start.x, y: rec.at.y - start.y)
    check(moved == CGPoint(x: 300, y: 100), "\(name): asked for 300,100 and moved \(Int(moved.x)),\(Int(moved.y))")
    for _ in 0 ..< 40 where c.isRemote { _ = c.handle(.mouseMoved, motion(location(p, -20, 0), -20, 0)); _ = wait(0.008) { false } }
    _ = wait(0.2) { !c.isRemote }
    check(!c.isRemote && !p.pinned && !p.hidden, "\(name): comes back")
    c.stop(); r.stop()
}

print("Several Macs on the network")
let silent = try! NWListener(using: .udp) // receives but never answers
var ignored: [NWConnection] = []
silent.newConnectionHandler = { ignored.append($0); $0.start(queue: .main) }
silent.start(queue: .main)
let wrong = Receiver(injector: Recorder(), advertise: false), right = Receiver(injector: Recorder(), advertise: false)
wrong.start(code: PairingCode.generate()); right.start(code: code)
_ = wait(5) { silent.port?.rawValue ?? 0 != 0 && wrong.port != nil && right.port != nil }
let many = Link()
many.start(code: code, direct: [silent.port!.rawValue, wrong.port!, right.port!].map {
    .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: $0)!)
})
check(wait(2) { many.isUsable } && right.isConnected && !wrong.isConnected, "the paired Mac connects promptly past the others")
_ = wait(8) { false }
check(many.isUsable && right.isConnected, "and stays connected")
many.stop(); wrong.stop(); right.stop(); silent.cancel()

print("The network dying mid-use")
/// Passes datagrams between the two ends until told to stop, like Wi-Fi going away.
final class Relay {
    var alive = true
    var port: UInt16? { listener.port?.rawValue }
    private let listener = try! NWListener(using: .udp), target: NWEndpoint
    private var links: [NWConnection] = []
    init(to target: NWEndpoint) {
        self.target = target
        listener.newConnectionHandler = { [unowned self] near in
            let far = NWConnection(to: self.target, using: .udp)
            self.links += [near, far]
            self.pass(near, far); self.pass(far, near)
            near.start(queue: .main); far.start(queue: .main)
        }
        listener.start(queue: .main)
    }
    private func pass(_ a: NWConnection, _ b: NWConnection) {
        a.receiveMessage { [weak self] d, _, _, e in
            guard let self else { return }
            if let d, self.alive { b.send(content: d, completion: .idempotent) }
            if e == nil { self.pass(a, b) }
        }
    }
    func stop() { links.forEach { $0.cancel() }; listener.cancel() }
}
do {
    let rec = Recorder(), r = Receiver(injector: rec, advertise: false), p = FakePointer()
    r.start(code: code)
    _ = wait(5) { r.port != nil }
    let relay = Relay(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: r.port!)!))
    _ = wait(5) { relay.port ?? 0 != 0 }
    let c = Controller(pointer: p, layout: one, capturesInput: false)
    var reason = ""
    c.onTripEnd = { reason = $0 }
    c.start(code: code, direct: [.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: relay.port!)!)])
    _ = wait(5) { c.link.isUsable }
    for _ in 0 ..< 2 { _ = c.handle(.mouseMoved, motion(edgePoint, 20, 0)) }
    _ = wait(2) { r.isActive }
    let press = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: edgePoint, mouseButton: .left)!
    _ = c.handle(.leftMouseDown, press)
    check(wait(2) { rec.log.last == "button0 down x1" } && c.isRemote, "on the other Mac with the button held")
    check(!c.tapRunning, "tests leave the real trackpad alone")
    relay.alive = false
    let t = Date()
    check(wait(4) { !c.isRemote } && !p.pinned && !p.hidden, String(format: "pointer comes back by itself after %.1f s", -t.timeIntervalSinceNow))
    check(reason.hasPrefix("Connection lost"), "and the log says why")
    check(wait(3) { !r.isActive } && rec.log.last == "button0 up x1", "the other Mac lets go of the button")
    relay.alive = true
    check(wait(8) { c.link.isUsable }, "reconnects when the network returns")
    c.stop(); r.stop(); relay.stop()
}

print("Finding the other Mac by itself (Bonjour)")
let r2 = Receiver(injector: rec), l2 = Link()
r2.start(code: code); l2.start(code: code)
check(wait(8) { l2.isUsable }, "found and connected")
l2.stop(); r2.stop()

print(failures == 0 ? "\nAll passed" : "\n\(failures) failed")
exit(failures == 0 ? 0 : 1)
