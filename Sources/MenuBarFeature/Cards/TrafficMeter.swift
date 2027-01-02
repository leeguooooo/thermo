// Adapted from Khizarshah01/cloche (MIT), d553ed9. See Cloche-LICENSE.txt.
import Foundation

/// Rates from cumulative port counters. A missing sample or disappearing port
/// is a discontinuity, not a wrapping UInt64 byte counter.
@available(macOS 26, *)
struct TrafficCounters: Sendable {
    var down: UInt64, up: UInt64
}

@available(macOS 26, *)
struct TrafficRate {
    var down: Double = 0, up: Double = 0
}

@available(macOS 26, *)
struct TrafficMeter {
    private var time: TimeInterval?
    private var previous: TrafficCounters?
    private var downAt: UInt64?, upAt: UInt64?

    /// Invalidate a direction as soon as any intervening reading drops;
    /// the history meter may publish less often than the reader observes.
    mutating func take(_ sample: TrafficCounters?, at now: TimeInterval,
                       interval: TimeInterval = 0) -> TrafficRate? {
        guard let time else {
            reset(sample, at: now)
            return nil
        }
        let gap = now - time
        if sample == nil || previous == nil {
            downAt = nil; upAt = nil
        } else if let s = sample, let p = previous {
            if s.down < p.down { downAt = nil }
            if s.up < p.up { upAt = nil }
        }
        previous = sample
        guard gap > 0, gap >= interval * 0.9 else { return nil }
        let seconds = max(gap, interval)
        func rate(_ count: UInt64?, _ start: UInt64?) -> Double {
            guard let count, let start, count >= start else { return 0 }
            return Double(count - start) / seconds
        }
        let result = TrafficRate(down: rate(sample?.down, downAt), up: rate(sample?.up, upAt))
        reset(sample, at: now)
        return result
    }

    private mutating func reset(_ sample: TrafficCounters?, at now: TimeInterval) {
        time = now; previous = sample; downAt = sample?.down; upAt = sample?.up
    }
}
