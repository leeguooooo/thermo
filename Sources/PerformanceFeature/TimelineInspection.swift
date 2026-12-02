import Foundation
import SystemServicesAPI

extension HistoryPoint {
    var timelineLoad: Double? { load.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
}

enum PerformanceTimelineSpan: Int, CaseIterable {
    case oneMinute = 1, fiveMinutes = 5, fifteenMinutes = 15

    var duration: TimeInterval { TimeInterval(rawValue * 60) }
}

/// A pinned view keeps the measurements that were on screen while the live buffer advances.
struct TimelineInspection {
    let history: [HistoryPoint]
    let events: [TimelineEvents.Event]
    let end: Date
    var time: Date
    var eventID: UUID?
    var zoomAnchor: Date?
}

/// Values shown in the inspector always come from one observed sample.
struct PerformanceTimelineWindow {
    let domain: ClosedRange<Date>
    let history: [HistoryPoint]
    let events: [TimelineEvents.Event]

    /// Align grid lines to their displayed clock time, including when a frozen window is zoomed.
    func tickDates(for span: PerformanceTimelineSpan) -> [Date] {
        let step: TimeInterval
        switch span { case .oneMinute: step = 15; case .fiveMinutes: step = 60; case .fifteenMinutes: step = 300 }
        let inset = span.duration * 0.055
        let start = domain.lowerBound.timeIntervalSinceReferenceDate + inset
        let last = domain.upperBound.timeIntervalSinceReferenceDate - inset
        return stride(from: ceil(start / step) * step, through: last, by: step).map(Date.init(timeIntervalSinceReferenceDate:))
    }

    init(history: [HistoryPoint], events: [TimelineEvents.Event], end: Date,
         span: PerformanceTimelineSpan, anchor: Date? = nil) {
        let start = end.addingTimeInterval(-span.duration)
        var upper = end
        if let anchor, anchor < start {
            // Zoom around the pinned moment without moving outside the captured 15 minutes.
            let earliestEnd = end.addingTimeInterval(-PerformanceTimelineSpan.fifteenMinutes.duration + span.duration)
            upper = max(earliestEnd, min(end, anchor.addingTimeInterval(span.duration / 2)))
        }
        let domain = upper.addingTimeInterval(-span.duration)...upper
        self.domain = domain
        // A clock adjustment can reuse a timestamp. The chart, peak links and
        // inspector must agree on the value at that time; prefer the later observation.
        var seen = Set<Date>()
        self.history = history.reversed().filter { domain.contains($0.time) && seen.insert($0.time).inserted }.reversed()
        self.events = events.filter { domain.contains($0.time) }.sorted { $0.time < $1.time }
    }

    var latest: HistoryPoint? { history.max { $0.time < $1.time } }

    enum PeakMetric {
        case temperature, load

        func value(in point: HistoryPoint) -> Double? {
            switch self {
            case .temperature: return [point.cpu, point.gpu].compactMap { $0 }.filter(\.isFinite).max()
            case .load: return point.timelineLoad
            }
        }
    }

    func peak(_ metric: PeakMetric) -> (value: Double, time: Date)? {
        var peak: (value: Double, time: Date)?
        for point in history {
            guard let value = metric.value(in: point) else { continue }
            if let existing = peak, existing.value > value || (existing.value == value && existing.time >= point.time) { continue }
            peak = (value, point.time)
        }
        return peak
    }

    func sample(near time: Date) -> HistoryPoint? {
        guard domain.contains(time) else { return nil }
        var best: HistoryPoint?
        // Half of the chart's maximum continuous interval. A click in a long blank
        // section should report the missing reading instead of adopting a distant one.
        var distance = HistoryChartSample.maximumInterval / 2
        for point in history {
            let delta = abs(point.time.timeIntervalSince(time))
            guard delta <= distance else { continue }
            if delta == distance, let best, point.time < best.time { continue }
            best = point
            distance = delta
        }
        return best
    }

    func adjacent(to time: Date, forward: Bool) -> HistoryPoint? {
        if forward {
            return history.lazy.filter { $0.time > time }.min { $0.time < $1.time }
        }
        return history.lazy.filter { $0.time < time }.max { $0.time < $1.time }
    }
}
