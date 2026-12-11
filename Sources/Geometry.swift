import CoreGraphics
import Foundation

/// A side of the screen. Coordinates everywhere are CoreGraphics global
/// coordinates: origin at the top-left of the main display, y grows downward.
enum Edge: String, Codable, CaseIterable {
    case left, right, top, bottom

    var opposite: Edge {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }

    var isVertical: Bool { self == .left || self == .right }

    /// How far a movement pushes out through this edge (negative = moving away from it).
    func outward(dx: CGFloat, dy: CGFloat) -> CGFloat {
        switch self {
        case .left: return -dx
        case .right: return dx
        case .top: return -dy
        case .bottom: return dy
        }
    }
}

/// The arrangement of one Mac's displays.
struct DisplayLayout: Equatable {
    let frames: [CGRect]

    init(frames: [CGRect]) {
        self.frames = frames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 900)] : frames
    }

    static func current() -> DisplayLayout {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return DisplayLayout(frames: []) }
        return DisplayLayout(frames: ids.prefix(Int(count)).map { CGDisplayBounds($0) })
    }

    var bounds: CGRect { frames.dropFirst().reduce(frames[0]) { $0.union($1) } }

    private func contains(_ p: CGPoint) -> Bool { frames.contains { $0.contains(p) } }

    private static func clamp(_ p: CGPoint, to r: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, r.minX), r.maxX - 1), y: min(max(p.y, r.minY), r.maxY - 1))
    }

    /// The display under a point, or the closest one if the point is off-screen.
    func display(at p: CGPoint) -> CGRect {
        if let hit = frames.first(where: { $0.contains(p) }) { return hit }
        func distance(_ r: CGRect) -> CGFloat {
            let c = Self.clamp(p, to: r)
            return hypot(c.x - p.x, c.y - p.y)
        }
        return frames.min { distance($0) < distance($1) }!
    }

    /// Moves a pointer, keeping it on a display.
    func move(from p: CGPoint, dx: CGFloat, dy: CGFloat) -> CGPoint {
        let target = CGPoint(x: p.x + dx, y: p.y + dy)
        return contains(target) ? target : Self.clamp(target, to: display(at: p))
    }

    /// True if the point touches `edge` and no other display continues beyond it.
    func isAtOuterEdge(_ p: CGPoint, _ edge: Edge) -> Bool {
        let d = display(at: p)
        let slack: CGFloat = 2
        switch edge {
        case .left: return p.x <= d.minX + slack && !contains(CGPoint(x: d.minX - 1, y: p.y))
        case .right: return p.x >= d.maxX - 1 - slack && !contains(CGPoint(x: d.maxX + 1, y: p.y))
        case .top: return p.y <= d.minY + slack && !contains(CGPoint(x: p.x, y: d.minY - 1))
        case .bottom: return p.y >= d.maxY - 1 - slack && !contains(CGPoint(x: p.x, y: d.maxY + 1))
        }
    }

    /// Position along an edge as 0...1, so differently sized screens line up.
    func fraction(of p: CGPoint, along edge: Edge) -> Double {
        let b = bounds
        let f = edge.isVertical ? (p.y - b.minY) / b.height : (p.x - b.minX) / b.width
        return Double(min(max(f, 0), 1))
    }

    /// The on-screen point at `fraction` along an edge.
    func point(on edge: Edge, fraction: Double) -> CGPoint {
        let b = bounds
        let f = CGFloat(fraction.isFinite ? min(max(fraction, 0), 1) : 0.5)
        if edge.isVertical {
            let y = min(b.minY + f * b.height, b.maxY - 1)
            let row = frames.filter { $0.minY <= y && y < $0.maxY }
            let d = (edge == .left ? row.min { $0.minX < $1.minX } : row.max { $0.maxX < $1.maxX })
                ?? display(at: CGPoint(x: edge == .left ? b.minX : b.maxX, y: y))
            return Self.clamp(CGPoint(x: edge == .left ? d.minX : d.maxX, y: y), to: d)
        } else {
            let x = min(b.minX + f * b.width, b.maxX - 1)
            let column = frames.filter { $0.minX <= x && x < $0.maxX }
            let d = (edge == .top ? column.min { $0.minY < $1.minY } : column.max { $0.maxY < $1.maxY })
                ?? display(at: CGPoint(x: x, y: edge == .top ? b.minY : b.maxY))
            return Self.clamp(CGPoint(x: x, y: edge == .top ? d.minY : d.maxY), to: d)
        }
    }
}

/// Requires a short deliberate push against an edge, so brushing it does not switch Macs.
struct EdgePush {
    var threshold: CGFloat = 30
    var window: TimeInterval = 0.3
    private var pushed: CGFloat = 0
    private var last: TimeInterval = -.infinity

    mutating func register(outward: CGFloat, atEdge: Bool, now: TimeInterval) -> Bool {
        guard atEdge, outward >= 0 else { reset(); return false }
        if now - last > window { pushed = 0 }
        if outward > 0 { last = now }
        pushed += outward
        guard pushed >= threshold else { return false }
        reset()
        return true
    }

    mutating func reset() { pushed = 0; last = -.infinity }
}

/// Works out single / double / triple clicks on the controlled Mac.
struct ClickCounter {
    private var button = -1, count = 0
    private var time: TimeInterval = -.infinity
    private var location = CGPoint.zero

    mutating func press(button: Int, at p: CGPoint, now: TimeInterval, interval: TimeInterval) -> Int {
        let repeated = button == self.button && now - time <= interval
            && hypot(p.x - location.x, p.y - location.y) <= 5
        count = repeated ? count + 1 : 1
        (self.button, time, location) = (button, now, p)
        return count
    }

    var current: Int { max(count, 1) }
}
