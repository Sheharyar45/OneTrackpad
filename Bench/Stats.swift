import Foundation

/// Turns send and arrival times into the numbers a person would feel.
///
/// `sent[i]` is when movement i was sent. Each arrival says "the other Mac now
/// reflects every movement up to `upTo`". That definition is fair both to a
/// protocol that delivers everything in order and to one that skips ahead.
struct LagReport: Codable {
    var samples = 0, missing = 0
    var p50 = 0.0, p95 = 0.0, p99 = 0.0, p999 = 0.0, max = 0.0
    /// Times the pointer stood still for over 50 ms while it should have been moving.
    var freezes = 0
    var longestFreeze = 0.0

    init(sent: [Double], arrivals: [(time: Double, upTo: Int)], countFreezes: Bool = true) {
        var lags: [Double] = [], next = 0, last: Double?
        for a in arrivals where a.upTo >= next {
            for i in next ... min(a.upTo, sent.count - 1) { lags.append((a.time - sent[i]) * 1000) }
            next = a.upTo + 1
            if countFreezes, let last {
                let gap = (a.time - last) * 1000
                if gap > 50 { freezes += 1 }
                longestFreeze = Swift.max(longestFreeze, gap)
            }
            last = a.time
        }
        samples = lags.count
        missing = sent.count - lags.count
        lags.sort()
        func p(_ q: Double) -> Double { lags.isEmpty ? .nan : lags[Swift.min(lags.count - 1, Int(Double(lags.count) * q))] }
        if !lags.isEmpty { (p50, p95, p99, p999, max) = (p(0.5), p(0.95), p(0.99), p(0.999), lags.last!) }
    }
}

struct LinkReport: Codable {
    var sent = 0, received = 0
    var roundTripMedian = 0.0
    var lossPercent: Double { 100 * (1 - Double(received) / Double(Swift.max(sent, 1))) }
}

struct RunReport: Codable {
    var label: String, transport: String, date: String
    var seconds: Double, movesPerSecond: Double
    var link: LinkReport
    var movement: LagReport, clicks: LagReport
}
