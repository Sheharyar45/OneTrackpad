import AppKit
import IOKit.pwr_mgt
import Network

/// Performs input on this Mac. Swapped for a recorder in tests.
protocol Injector: AnyObject {
    var canInject: Bool { get }
    func layout() -> DisplayLayout
    func pointerLocation() -> CGPoint?
    func wake()
    func move(to p: CGPoint, dx: Double, dy: Double, dragging: Int?, flags: UInt64)
    func button(_ number: Int, down: Bool, at p: CGPoint, clicks: Int, flags: UInt64)
    func scroll(_ s: ScrollData, at p: CGPoint, flags: UInt64)
    func key(code: Int, down: Bool, flags: UInt64, isRepeat: Bool)
    func modifiers(code: Int, flags: UInt64)
}

/// Runs on the Mac being controlled: accepts the paired Mac and replays its input.
final class Receiver {
    private let injector: Injector
    private var listener: NWListener?
    private var channel: Channel?
    private var pending: [Channel] = []
    private var timer: Timer?
    private var stopped = true
    private var code = ""
    private let advertise: Bool

    private var session: Int?
    private var edge = Edge.left
    private var position = CGPoint.zero
    private var push = EdgePush()
    private var clicks = ClickCounter()
    private var heldButtons: [Int] = []
    private var heldKeys: Set<Int> = []
    private var heldModifiers: [Int] = []
    private var flags: UInt64 = 0
    private var lastMove: TimeInterval = 0
    private var lastHeard: TimeInterval = 0
    private var lastWake: TimeInterval = 0
    private var reportedReady: Bool?

    private(set) var isConnected = false
    private(set) var port: UInt16?
    private(set) var listenError: String?
    var isActive: Bool { session != nil }
    var onChange: (() -> Void)?

    init(injector: Injector, advertise: Bool = true) {
        self.injector = injector
        self.advertise = advertise
    }

    func start(code: String) {
        stop()
        stopped = false
        self.code = code
        listen()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        stopped = true
        timer?.invalidate(); timer = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel(); listener = nil
        channel?.close()
        pending.forEach { $0.close() }
        pending = []
        port = nil
    }

    private func listen() {
        guard !stopped, let l = try? NWListener(using: secureParameters(code: code)) else { return }
        if advertise { l.service = NWListener.Service(type: bonjourType) }
        l.newConnectionHandler = { [weak self] in self?.accept($0) }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.port = l?.port?.rawValue
                self.listenError = nil
            case .waiting(let e): self.listenError = e.localizedDescription
            case .failed(let e):
                self.listenError = e.localizedDescription
                l?.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.listen() }
            default: break
            }
            self.onChange?()
        }
        l.start(queue: .main)
        listener = l
    }

    private func accept(_ connection: NWConnection) {
        // Connections that have not proved they know the code are capped and time out.
        guard pending.count < 8 else { return connection.cancel() }
        let c = Channel(connection)
        pending.append(c)
        c.onClose = { [weak self, weak c] in self?.pending.removeAll { $0 === c } }
        c.onReady = { [weak self, weak c] in
            guard let self, let c else { return }
            self.pending.removeAll { $0 === c }
            self.channel?.close()
            self.channel = c
            self.isConnected = true
            self.lastHeard = ProcessInfo.processInfo.systemUptime
            self.reportedReady = nil
            c.onMessage = { [weak self] in self?.handle($0) }
            c.onClose = { [weak self, weak c] in
                guard let self, self.channel === c else { return }
                self.channel = nil
                self.isConnected = false
                self.deactivate()
                self.onChange?()
            }
            self.reportStatus()
            self.onChange?()
        }
        c.start()
    }

    private func tick() {
        reportStatus()
        if channel != nil, ProcessInfo.processInfo.systemUptime - lastHeard > 3 { channel?.close() }
    }

    private func reportStatus() {
        let ready = injector.canInject
        guard channel != nil, ready != reportedReady else { return }
        reportedReady = ready
        channel?.send(.status(version: protocolVersion, ready: ready))
    }

    func handle(_ message: Message) {
        let now = ProcessInfo.processInfo.systemUptime
        lastHeard = now
        switch message {
        case .ping:
            channel?.send(.pong)
        case .enter(let id, let edge, let fraction):
            deactivate()
            session = id
            self.edge = edge
            push.reset()
            position = injector.layout().point(on: edge, fraction: fraction)
            lastMove = now
            injector.wake()
            lastWake = now
            injector.move(to: position, dx: 0, dy: 0, dragging: nil, flags: 0)
            onChange?()
        case .release(let id):
            if id == session { deactivate(); onChange?() }
        default:
            guard session != nil else { return }
            if now - lastWake > 15 { injector.wake(); lastWake = now }
            replay(message, now: now)
        }
    }

    private func replay(_ message: Message, now: TimeInterval) {
        switch message {
        case .move(let dx, let dy):
            guard dx.isFinite, dy.isFinite else { return }
            let layout = injector.layout()
            // After a pause, pick up wherever this Mac's own trackpad left the pointer.
            if now - lastMove > 0.25, let p = injector.pointerLocation() { position = p }
            lastMove = now
            position = layout.move(from: position, dx: dx, dy: dy)
            injector.move(to: position, dx: dx, dy: dy, dragging: heldButtons.first, flags: flags)
            let leaving = push.register(outward: edge.outward(dx: dx, dy: dy),
                                        atEdge: heldButtons.isEmpty && layout.isAtOuterEdge(position, edge), now: now)
            if leaving, let id = session {
                channel?.send(.leave(session: id, fraction: layout.fraction(of: position, along: edge)))
                deactivate()
                onChange?()
            }
        case .button(let number, let down, let f):
            guard (0 ..< 32).contains(number), down != heldButtons.contains(number) else { return }
            flags = f
            if now - lastMove > 0.25, let p = injector.pointerLocation() { position = p }
            var count = clicks.current
            if down {
                count = clicks.press(button: number, at: position, now: now, interval: NSEvent.doubleClickInterval)
                heldButtons.append(number)
            } else {
                heldButtons.removeAll { $0 == number }
            }
            injector.button(number, down: down, at: position, clicks: count, flags: f)
        case .scroll(let s, let f):
            if now - lastMove > 0.25, let p = injector.pointerLocation() { position = p }
            injector.scroll(s, at: position, flags: f)
        case .key(let code, let down, let f, let isRepeat):
            guard (0 ..< 256).contains(code) else { return }
            flags = f
            if down { heldKeys.insert(code) } else if heldKeys.remove(code) == nil { return }
            injector.key(code: code, down: down, flags: f, isRepeat: isRepeat)
        case .modifiers(let code, let f):
            guard (0 ..< 256).contains(code) else { return }
            flags = f
            if let i = heldModifiers.firstIndex(of: code) { heldModifiers.remove(at: i) } else { heldModifiers.append(code) }
            injector.modifiers(code: code, flags: f)
        default: break
        }
    }

    /// Lets go of everything, so nothing stays pressed when the pointer leaves or the link drops.
    private func deactivate() {
        guard session != nil else { return }
        session = nil
        for b in heldButtons { injector.button(b, down: false, at: position, clicks: 1, flags: 0) }
        for k in heldKeys { injector.key(code: k, down: false, flags: 0, isRepeat: false) }
        // Caps Lock (57) is a toggle, not something held down.
        let caps = flags & CGEventFlags.maskAlphaShift.rawValue
        for m in heldModifiers where m != 57 { injector.modifiers(code: m, flags: caps) }
        heldButtons = []; heldKeys = []; heldModifiers = []
        flags = 0
    }
}

/// The real thing: posts events into macOS. Needs the Accessibility permission.
final class SystemInjector: Injector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var cached = DisplayLayout.current()
    private var observer: NSObjectProtocol?

    init() {
        source?.localEventsSuppressionInterval = 0
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.cached = .current() }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    var canInject: Bool { AXIsProcessTrusted() }
    func layout() -> DisplayLayout { cached }
    func pointerLocation() -> CGPoint? { CGEvent(source: nil)?.location }
    func wake() { declareUserActivity() }

    func move(to p: CGPoint, dx: Double, dy: Double, dragging: Int?, flags: UInt64) {
        let type: CGEventType
        switch dragging {
        case nil: type = .mouseMoved
        case 0: type = .leftMouseDragged
        case 1: type = .rightMouseDragged
        default: type = .otherMouseDragged
        }
        let e = mouseEvent(type, at: p, button: dragging ?? 0, flags: flags)
        e?.setDoubleValueField(.mouseEventDeltaX, value: dx)
        e?.setDoubleValueField(.mouseEventDeltaY, value: dy)
        e?.post(tap: .cghidEventTap)
    }

    func button(_ number: Int, down: Bool, at p: CGPoint, clicks: Int, flags: UInt64) {
        let type: CGEventType
        switch number {
        case 0: type = down ? .leftMouseDown : .leftMouseUp
        case 1: type = down ? .rightMouseDown : .rightMouseUp
        default: type = down ? .otherMouseDown : .otherMouseUp
        }
        let e = mouseEvent(type, at: p, button: number, flags: flags)
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        e?.post(tap: .cghidEventTap)
    }

    private func mouseEvent(_ type: CGEventType, at p: CGPoint, button: Int, flags: UInt64) -> CGEvent? {
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p,
                        mouseButton: CGMouseButton(rawValue: UInt32(button)) ?? .center)
        e?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        e?.flags = CGEventFlags(rawValue: flags)
        return e
    }

    func scroll(_ s: ScrollData, at p: CGPoint, flags: UInt64) {
        let e = makeScrollEvent(s, source: source)
        e?.location = p
        e?.flags = CGEventFlags(rawValue: flags)
        e?.post(tap: .cghidEventTap)
    }

    func key(code: Int, down: Bool, flags: UInt64, isRepeat: Bool) {
        let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
        e?.flags = CGEventFlags(rawValue: flags)
        if isRepeat { e?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        e?.post(tap: .cghidEventTap)
    }

    func modifiers(code: Int, flags: UInt64) {
        let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true)
        e?.type = .flagsChanged
        e?.flags = CGEventFlags(rawValue: flags)
        e?.post(tap: .cghidEventTap)
    }
}

func readScroll(_ e: CGEvent) -> ScrollData {
    ScrollData(
        lineX: Int(e.getIntegerValueField(.scrollWheelEventDeltaAxis2)),
        lineY: Int(e.getIntegerValueField(.scrollWheelEventDeltaAxis1)),
        fixedX: e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2),
        fixedY: e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1),
        pointX: e.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
        pointY: e.getDoubleValueField(.scrollWheelEventPointDeltaAxis1),
        continuous: e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0,
        phase: Int(e.getIntegerValueField(.scrollWheelEventScrollPhase)),
        momentum: Int(e.getIntegerValueField(.scrollWheelEventMomentumPhase)))
}

func makeScrollEvent(_ s: ScrollData, source: CGEventSource?) -> CGEvent? {
    let e = CGEvent(scrollWheelEvent2Source: source, units: s.continuous ? .pixel : .line,
                    wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0)
    e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: s.continuous ? 1 : 0)
    // Order matters: setting the line delta overwrites the finer-grained ones.
    e?.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(s.lineY))
    e?.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(s.lineX))
    e?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: s.fixedY)
    e?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: s.fixedX)
    e?.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: s.pointY)
    e?.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: s.pointX)
    e?.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(s.phase))
    e?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(s.momentum))
    return e
}

private var activityAssertion: IOPMAssertionID = 0
/// Wakes the display and keeps it from dimming while it is being used from afar.
func declareUserActivity() {
    IOPMAssertionDeclareUserActivity("OneTrackpad in use" as CFString, kIOPMUserActiveLocal, &activityAssertion)
}
