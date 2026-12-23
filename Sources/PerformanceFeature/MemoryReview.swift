import CleanKit
import SwiftUI
import ThermoL10n
import ThermoUI

struct MemoryReview {
    let reading: MemoryBreakdown
    let activity: MemoryActivity?
    var tone: Color {
        switch reading.pressure {
        case .critical: return Theme.danger
        case .warning: return Theme.caution
        case .normal: return Theme.good
        case .unknown: return Theme.textSecondary
        }
    }
    var title: String {
        if reading.pressure == .unknown { return tr("Memory pressure unavailable") }
        if !reading.pressure.isHigh { return tr("Memory pressure is normal") }
        if let activity, activity.swapReadBytesPerSecond + activity.swapWriteBytesPerSecond >= 32 * 1_048_576 {
            return tr("High memory pressure and active swapping")
        }
        return tr("Memory pressure is elevated")
    }
    var detail: String {
        if reading.pressure.isHigh {
            return tr("Check recent growth first. Save your work before quitting an app, then compare pressure and swap rates.")
        }
        return tr("Retained swap alone does not indicate a slowdown. Look for rising pressure and repeated transfers.")
    }
    var metrics: [String] {
        [MachinePulse.memoryName(reading.pressure),
         activity.map { String(format: "%.1f", $0.swapReadBytesPerSecond / 1_048_576) } ?? "—",
         activity.map { String(format: "%.1f", $0.swapWriteBytesPerSecond / 1_048_576) } ?? "—",
         reading.swapReadable == false ? "—" : MemoryFormat.string(bytes: reading.swapUsed)]
    }
}

/// Compare the same presentation group across two real samples. A missing
/// group in a thresholded history is unknown, never a zero-byte baseline.
struct MemoryChange: Identifiable {
    let id: String
    let name: String
    let before: Int
    let current: Int
    let elapsed: TimeInterval
    var delta: Int { current - before }

    static func rising(_ programs: [MemoryProgram], history: [ProgramMemoryRecord], now: Date,
                       minutes: Int) -> [MemoryChange] {
        let cutoff = now.addingTimeInterval(-Double(minutes * 60))
        let samples = history.filter { $0.t >= cutoff && now.timeIntervalSince($0.t) >= 4 }
        return programs.compactMap { p -> MemoryChange? in
            guard let current = p.footprintKB, let old = samples.first(where: { $0.programs[p.id] != nil }),
                  let before = old.programs[p.id], current > before else { return nil }
            return Self(id: p.id, name: p.name, before: before, current: current, elapsed: now.timeIntervalSince(old.t))
        }.sorted { $0.delta == $1.delta ? $0.id < $1.id : $0.delta > $1.delta }
    }
}

extension MemoryPage {
    func pressureReview(_ b: MemoryBreakdown) -> some View {
        let review = MemoryReview(reading: b, activity: model.activity)
        let values = review.metrics
        let largest = model.programs.filter { $0.footprintKB != nil }.max { $0.memoryKB < $1.memoryKB }
        let top = largest.map { $0.name + "  ·  " + MemoryFormat.string(kibibytes: $0.memoryKB) }
        let summary = b.pressure.isHigh ? [top, review.detail].compactMap { $0 }.joined(separator: "    ") : review.detail
        return ResourceReview("memorychip", tone: review.tone, title: review.title, detail: summary,
                              metrics: [.init(tr("Pressure"), values[0]), .init(tr("Swap in · MiB/s"), values[1]),
                                        .init(tr("Swap out · MiB/s"), values[2]), .init(tr("Swap on the disk"), values[3])],
                              sampled: b.sampled, mark: comparison?.reading.sampled, previous: comparison?.metrics ?? []) {
            comparison = comparison == nil ? review : nil
        }
    }

    var growthReview: some View {
        let rows = MemoryChange.rising(model.programs, history: model.programReadings,
                                       now: model.sampled ?? Date(), minutes: growthMinutes)
        return VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: tr("Growing programs")) {
                ThermoTabs(selection: $growthMinutes, options: [5, 30, 60].map { ($0, tr("%1$@ min", String($0))) },
                           size: .small, label: tr("Time range"))
            }
            Text(tr("Each row compares the oldest available sample in this window with now. Changes include new helpers."))
                .font(Theme.secondary).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if rows.isEmpty {
                Text(tr("No increases to show yet. History covers groups above 200 MiB."))
                    .font(Theme.body).foregroundStyle(Theme.textSecondary).padding(16).glass()
            } else {
                InspectorPanel {
                    ForEach(rows.prefix(30)) { row in
                        Button {
                            search = row.name
                            expanded.insert(row.id)
                            section = .programs
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(row.name).font(Theme.rowTitle).lineLimit(1)
                                    Text(MemorySuspects.duration(row.elapsed)).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                                Text(MemoryFormat.string(kibibytes: row.before) + " → " + MemoryFormat.string(kibibytes: row.current))
                                    .font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                                Text("+" + MemoryFormat.string(kibibytes: row.delta)).font(Theme.figure(.row))
                                    .foregroundStyle(Theme.caution).frame(minWidth: 90, alignment: .trailing)
                                Image(systemName: "chevron.right").font(Theme.caption)
                            }.padding(13).contentShape(Rectangle())
                        }.buttonStyle(.plain).hoverHighlight()
                    }
                }
            }
            if !model.suspects.isEmpty { suspectsCard }
        }
    }
}
