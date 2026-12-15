import Foundation

/// Only compare the same browser tab on the same page. A missing reading,
/// navigation or sleep gap starts a fresh sequence.
struct BackgroundGrowth {
    struct Reading {
        let id: String
        let url: String
        let mib: Double
    }
    private struct Sample {
        let reading: Reading
        let at: Date
        let streak: Int
    }
    private var previous: [String: Sample] = [:]
    private var warned: [String: Date] = [:]

    mutating func observe(_ rows: [Reading], at now: Date) -> [Reading] {
        var next: [String: Sample] = [:]
        var alerts: [Reading] = []
        warned = warned.filter { now.timeIntervalSince($0.value) < 900 }
        for row in rows where !row.id.isEmpty && !row.url.isEmpty && row.mib.isFinite && row.mib >= 0 {
            var streak = 0
            if let last = previous[row.id], last.reading.url == row.url {
                let seconds = now.timeIntervalSince(last.at)
                if (45...150).contains(seconds), (row.mib - last.reading.mib) * 60 >= 1.5 * seconds {
                    streak = last.streak + 1
                }
            }
            next[row.id] = Sample(reading: row, at: now, streak: streak)
            if streak >= 2 && warned[row.id] == nil {
                alerts.append(row)
                warned[row.id] = now
            }
        }
        previous = next
        return alerts
    }
}
