import AppKit
import Network

/// Finds the paired Mac on the local network and keeps a connection to it.
final class Link {
    private var browser: NWBrowser?
    private var endpoints: [NWEndpoint] = []
    private var code = ""
    private var channel: Channel?
    /// Connections being tried, or resting briefly after failing, by Mac.
    private var attempts: [NWEndpoint: Channel] = [:]
    private var timer: Timer?
    private var stopped = true
    private var lastPong: TimeInterval = 0
    private var failures = 0

    private(set) var isConnected = false
    private(set) var peerReady = false
    private(set) var peerName: String?
    private(set) var versionMismatch = false
    private(set) var browseError: String?
    var foundAny: Bool { !endpoints.isEmpty }
    /// Found a Mac but could not get through several times: most likely a wrong code.
    var codeLooksWrong: Bool { !isConnected && foundAny && failures >= 3 }
    var isUsable: Bool { isConnected && peerReady && !versionMismatch }
    var silence: TimeInterval { ProcessInfo.processInfo.systemUptime - lastPong }

    var onChange: (() -> Void)?
    var onMessage: ((Message) -> Void)?

    /// `direct` skips Bonjour and is used by the tests.
    func start(code: String, direct: [NWEndpoint] = []) {
        stop()
        stopped = false
        self.code = code
        if direct.isEmpty { browse() } else { endpoints = direct; connect() }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        stopped = true
        timer?.invalidate(); timer = nil
        browser?.stateUpdateHandler = nil
        browser?.cancel(); browser = nil
        channel?.close()
        let open = attempts.values
        attempts = [:]
        open.forEach { $0.close() }
        endpoints = []
        failures = 0
    }

    func send(_ m: Message) { channel?.send(m) }

    private func browse() {
        guard !stopped else { return }
        let b = NWBrowser(for: .bonjour(type: bonjourType, domain: nil), using: NWParameters())
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            self.endpoints = results.map(\.endpoint)
            self.connect()
            self.onChange?()
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self else { return }
            switch state {
            case .ready: self.browseError = nil
            case .waiting(let e): self.browseError = e.localizedDescription
            case .failed(let e):
                self.browseError = e.localizedDescription
                b?.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.browse() }
            default: break
            }
            self.onChange?()
        }
        b.start(queue: .main)
        browser = b
    }

    /// Tries every Mac found at once. Only the one with the matching code can
    /// complete the handshake, so one that never answers cannot hold it up.
    private func connect() {
        guard !stopped, channel == nil else { return }
        for endpoint in endpoints where attempts[endpoint] == nil { attempt(endpoint) }
    }

    private func attempt(_ endpoint: NWEndpoint) {
        let c = Channel(NWConnection(to: endpoint, using: secureParameters(code: code)))
        attempts[endpoint] = c
        c.onReady = { [weak self, weak c] in
            guard let self, let c else { return }
            guard self.channel == nil else { return c.close() }
            self.channel = c
            self.isConnected = true
            self.failures = 0
            self.lastPong = ProcessInfo.processInfo.systemUptime
            if case .service(let name, _, _, _) = endpoint { self.peerName = name }
            for other in self.attempts.values where other !== c { other.close() }
            self.onChange?()
        }
        c.onMessage = { [weak self] m in
            guard let self else { return }
            self.lastPong = ProcessInfo.processInfo.systemUptime
            switch m {
            case .status(let version, let ready):
                self.versionMismatch = version != protocolVersion
                self.peerReady = ready
                self.onChange?()
            case .pong: break
            default: self.onMessage?(m)
            }
        }
        c.onClose = { [weak self, weak c] in
            guard let self else { return }
            if self.channel === c {
                self.channel = nil
                self.isConnected = false
                self.peerReady = false
            } else if self.channel == nil {
                self.failures += 1
            }
            self.onChange?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.attempts[endpoint]?.isClosed == true else { return }
                self.attempts[endpoint] = nil
                self.connect()
            }
        }
        c.start()
    }

    private func tick() {
        guard isConnected else { return connect() }
        channel?.send(.ping)
        if silence > 4 { channel?.close() }
    }
}

/// Runs on the Mac with the trackpad: watches for the pointer pushing through
/// the chosen edge, then diverts input to the other Mac until it comes back.
final class Controller {
    let link = Link()
    var edge = Edge.right { didSet { if edge != oldValue { goLocal("Side changed"); push.reset() } } }
    var keyboardFollows = true
    var onChange: (() -> Void)?
    var onTripEnd: ((String) -> Void)?

    private(set) var isRemote = false
    private(set) var tapRunning = false
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var timer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    private var layout: DisplayLayout
    private let pointer: Pointer
    private var push = EdgePush()
    private var session = 0
    private var crossing = CGPoint.zero
    private var trip = TripStats()
    private var ignoreMotionUntil: TimeInterval = 0
    private var heldLocally: Set<Int> = []
    private var lastActivity: TimeInterval = 0

    init(pointer: Pointer = SystemPointer(), layout: DisplayLayout = .current()) {
        self.pointer = pointer
        self.layout = layout
    }

    static let hotKeyCode = 40 // K
    static let hotKeyFlags: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]

    /// `direct` skips Bonjour and is used by the tests.
    func start(code: String?, direct: [NWEndpoint] = []) {
        stop()
        link.onChange = { [weak self] in
            guard let self else { return }
            if self.isRemote, !self.link.isUsable { self.goLocal("Connection lost") }
            self.onChange?()
        }
        link.onMessage = { [weak self] m in
            guard let self, case .leave(let id, let fraction) = m, self.isRemote, id == self.session else { return }
            self.goLocal("Returned through edge", at: self.layout.point(on: self.edge, fraction: fraction), notify: false)
        }
        if let code { link.start(code: code, direct: direct) }

        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t

        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            observe(ws, name) { [weak self] in self?.goLocal("Sleep") }
        }
        observe(DistributedNotificationCenter.default(), .init("com.apple.screenIsLocked")) { [weak self] in self?.goLocal("Locked") }
        observe(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.goLocal("Displays changed")
            self?.layout = .current()
        }
        tick()
    }

    func stop() {
        goLocal("Stopped")
        link.stop()
        stopTap()
        timer?.invalidate(); timer = nil
        observers.forEach { $0.0.removeObserver($0.1) }
        observers = []
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping () -> Void) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { _ in body() }))
    }

    private func tick() {
        // Drop the tap at once if permission is revoked: a tap macOS no longer
        // trusts can otherwise hold up this Mac's own input.
        let trusted = AXIsProcessTrusted()
        if trusted, tap == nil { startTap() } else if !trusted, tap != nil { goLocal("Permission removed"); stopTap() }
        if isRemote {
            trip.longestSilence = max(trip.longestSilence, link.silence)
            if link.silence > 1.75 { goLocal("Other Mac stopped responding") }
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastActivity > 15 { lastActivity = now; declareUserActivity() }
        }
    }

    // MARK: Switching

    func toggle() {
        if isRemote { goLocal("Switched by hand") } else if link.isUsable, tapRunning {
            let p = CGEvent(source: nil)?.location ?? .zero
            goRemote(from: p, fraction: layout.fraction(of: p, along: edge))
        }
    }

    private func goRemote(from p: CGPoint, fraction: Double) {
        guard !isRemote, link.isUsable else { return }
        isRemote = true
        session += 1
        push.reset()
        crossing = p
        trip = TripStats()
        // Keys already down belong to this Mac; their release must reach it too.
        heldLocally = Set((0 ..< 128).filter { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0)) })
        pointer.setHidden(true)
        pointer.setPinned(true)
        link.send(.enter(session: session, edge: edge.opposite, fraction: fraction))
        onChange?()
    }

    func goLocal(_ reason: String, at p: CGPoint? = nil, notify: Bool = true) {
        guard isRemote else { return }
        isRemote = false
        onTripEnd?(trip.summary(reason: reason))
        if notify { link.send(.release(session: session)) }
        push.reset()
        pointer.warp(to: p ?? crossing)
        pointer.setPinned(false)
        pointer.setHidden(false)
        ignoreMotionUntil = ProcessInfo.processInfo.systemUptime + 0.05
        onChange?()
    }

    // MARK: Event tap

    private func startTap() {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
            .scrollWheel, .keyDown, .keyUp, .flagsChanged,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, info in
            let me = Unmanaged<Controller>.fromOpaque(info!).takeUnretainedValue()
            return me.handle(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        tap = t
        tapSource = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tapRunning = true
        onChange?()
    }

    private func stopTap() {
        guard let t = tap else { return }
        CGEvent.tapEnable(tap: t, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CFMachPortInvalidate(t)
        tap = nil; tapSource = nil
        tapRunning = false
        onChange?()
    }

    /// Returns true if the event must not reach this Mac.
    func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            goLocal(type == .tapDisabledByTimeout ? "Input capture timed out" : "Input capture disabled")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        if type == .keyDown, Int(e.getIntegerValueField(.keyboardEventKeycode)) == Self.hotKeyCode,
           e.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift]) == Self.hotKeyFlags,
           isRemote || link.isUsable {
            if e.getIntegerValueField(.keyboardEventAutorepeat) == 0 { toggle() }
            return true
        }
        return isRemote ? forward(type, e) : watchEdge(type, e)
    }

    private func watchEdge(_ type: CGEventType, _ e: CGEvent) -> Bool {
        guard type == .mouseMoved, link.isUsable else {
            if type != .mouseMoved { push.reset() }
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= ignoreMotionUntil else { return false }
        let p = e.location
        let outward = edge.outward(dx: CGFloat(e.getDoubleValueField(.mouseEventDeltaX)),
                                   dy: CGFloat(e.getDoubleValueField(.mouseEventDeltaY)))
        guard push.register(outward: outward, atEdge: layout.isAtOuterEdge(p, edge), now: now) else { return false }
        goRemote(from: p, fraction: layout.fraction(of: p, along: edge))
        return true
    }

    private func forward(_ type: CGEventType, _ e: CGEvent) -> Bool {
        let flags = e.flags.rawValue
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            forwardMotion(e)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            link.send(.button(number: Int(e.getIntegerValueField(.mouseEventButtonNumber)), down: true, flags: flags))
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            link.send(.button(number: Int(e.getIntegerValueField(.mouseEventButtonNumber)), down: false, flags: flags))
        case .scrollWheel:
            link.send(.scroll(readScroll(e), flags: flags))
        case .keyDown, .keyUp, .flagsChanged:
            guard keyboardFollows else { return false }
            let code = Int(e.getIntegerValueField(.keyboardEventKeycode))
            if heldLocally.contains(code) {
                if type != .keyDown { heldLocally.remove(code) }
                return false
            }
            if type == .flagsChanged {
                link.send(.modifiers(code: code, flags: flags))
            } else {
                link.send(.key(code: code, down: type == .keyDown, flags: flags,
                               isRepeat: e.getIntegerValueField(.keyboardEventAutorepeat) != 0))
            }
        default: return false
        }
        return true
    }

    /// Uses only the reported movement. The hidden pointer's position is not
    /// reliable while it is pinned, so it must never be turned into motion.
    private func forwardMotion(_ e: CGEvent) {
        let dx = e.getDoubleValueField(.mouseEventDeltaX)
        let dy = e.getDoubleValueField(.mouseEventDeltaY)
        trip.record(location: e.location, dx: dx, dy: dy)
        if dx != 0 || dy != 0 { link.send(.move(dx: dx, dy: dy)) }
    }
}

/// A one-line summary of each visit to the other Mac, for troubleshooting.
/// Records distances and timings only, never keys or clicks.
struct TripStats {
    private let start = ProcessInfo.processInfo.systemUptime
    private var events = 0, travelX = 0.0, travelY = 0.0, largest = 0.0
    private var low: CGPoint?, high = CGPoint.zero
    var longestSilence: TimeInterval = 0

    mutating func record(location p: CGPoint, dx: Double, dy: Double) {
        events += 1
        travelX += dx; travelY += dy
        largest = max(largest, abs(dx), abs(dy))
        let l = low ?? p, h = low == nil ? p : high
        low = CGPoint(x: min(l.x, p.x), y: min(l.y, p.y))
        high = CGPoint(x: max(h.x, p.x), y: max(h.y, p.y))
    }

    func summary(reason: String) -> String {
        let l = low ?? .zero
        return String(format: "%@ after %.1fs: %d moves, travel %.0f,%.0f, largest step %.0f, position %.0f,%.0f to %.0f,%.0f, longest network gap %.2fs",
                      reason, ProcessInfo.processInfo.systemUptime - start, events, travelX, travelY, largest,
                      l.x, l.y, high.x, high.y, longestSilence)
    }
}

enum Log {
    static let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/OneTrackpad.log")

    static func write(_ line: String) {
        let entry = Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if size < 200_000, let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: entry)
        } else {
            try? entry.write(to: url)
        }
    }
}

/// Control over this Mac's own pointer. Swapped for a fake in tests.
protocol Pointer: AnyObject {
    func warp(to p: CGPoint)
    func setPinned(_ pinned: Bool)
    func setHidden(_ hidden: Bool)
}

final class SystemPointer: Pointer {
    private var isHidden = false

    func warp(to p: CGPoint) { CGWarpMouseCursorPosition(p) }
    func setPinned(_ pinned: Bool) { CGAssociateMouseAndMouseCursorPosition(pinned ? 0 : 1) }

    func setHidden(_ hidden: Bool) {
        guard hidden != isHidden else { return }
        Self.allowHidingInBackground
        let result = hidden ? CGDisplayHideCursor(CGMainDisplayID()) : CGDisplayShowCursor(CGMainDisplayID())
        if result == .success || !hidden { isHidden = hidden }
    }

    /// macOS only lets the frontmost app hide the pointer unless this private
    /// flag is set. If it ever disappears, the pointer just stays visible.
    private static let allowHidingInBackground: Void = {
        typealias DefaultConnection = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        let all = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let a = dlsym(all, "_CGSDefaultConnection"), let b = dlsym(all, "CGSSetConnectionProperty") else { return }
        let cid = unsafeBitCast(a, to: DefaultConnection.self)()
        _ = unsafeBitCast(b, to: SetProperty.self)(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }()
}
