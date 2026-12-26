import Charts
import CleanKit
import SwiftUI
import ThermoL10n
import ThermoUI

/// Older readings have load, not utilization. Keep this axis and its units
/// separate from the live CPU chart. Stored rows are never action targets.
struct LoadReplay: View {
    @State private var expanded = false
    @State private var hours = 1
    @State private var records: [PulseRecord] = []
    @State private var position = 0.0
    @State private var loading = false
    @State private var loadedHours = 0
    @Environment(\.windowSamplingActive) private var visible

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    ThermoTabs(selection: $hours, options: [1, 6, 24].map { ($0, tr("%1$@ h", String($0))) },
                               size: .small, label: tr("Time range"))
                    Spacer()
                    if !records.isEmpty {
                        Button(tr("View peak")) { selectPeak() }.buttonStyle(PillButtonStyle()).controlSize(.small)
                    }
                }
                if loading {
                    ProgressView().controlSize(.small)
                } else if records.isEmpty {
                    Text(tr("No history yet. Thermo.app records it in the background once a minute; open Thermo once and leave it running."))
                        .font(Theme.secondary)
                } else {
                    let index = min(records.count - 1, max(0, Int(position)))
                    let record = records[index]
                    Chart {
                        ForEach(Self.line(records)) { item in
                            if item.isolated {
                                PointMark(x: .value("Time", item.time), y: .value("Load", item.value))
                                    .symbolSize(22).foregroundStyle(Theme.caution)
                            } else {
                                LineMark(x: .value("Time", item.time), y: .value("Load", item.value), series: .value("Segment", item.segment))
                                    .foregroundStyle(Theme.caution)
                            }
                        }
                        RuleMark(x: .value("Time", record.t)).foregroundStyle(Theme.textSecondary)
                        PointMark(x: .value("Time", record.t), y: .value("Load", record.load1)).foregroundStyle(Theme.accent)
                    }.frame(height: 86)
                    if records.count > 1 {
                        Slider(value: $position, in: 0...Double(records.count - 1), step: 1)
                            .accessibilityLabel(tr("Time range"))
                    }
                    HStack {
                        Text(record.t, style: .date)
                        Text(record.t, style: .time)
                        Spacer()
                        Text(tr("load %1$@", String(format: "%.1f", record.load1)))
                        Text(tr("Pressure: %1$@", MachinePulse.memoryName(record.memory)))
                    }.font(Theme.secondary.monospacedDigit())
                    ForEach(Array(record.top.enumerated()), id: \.offset) { _, program in
                        HStack {
                            Text(program.name).lineLimit(1)
                            Spacer()
                            Text(String(format: "%.1f%%", program.cpu / Double(max(1, record.cores))))
                            Text(MemoryFormat.string(kibibytes: program.memoryKB)).frame(minWidth: 85, alignment: .trailing)
                        }.font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    }
                }
            }.padding(.top, 10)
        } label: {
            Label(tr("Load, last %1$@ h", String(hours)), systemImage: "clock.arrow.circlepath").font(Theme.rowTitle)
        }
        .task(id: expanded && visible ? hours : 0) {
            guard expanded else { records = []; return }
            // A covered window keeps what is shown and where the slider stands.
            guard visible else { return }
            loading = records.isEmpty || loadedHours != hours
            let since = Date().addingTimeInterval(-Double(hours) * 3600)
            let history = await Task.detached(priority: .utility) { PulseHistory().records(since: since) }.value
            guard !Task.isCancelled else { return }
            let index = Int(position)
            let shown = loadedHours == hours && records.indices.contains(index) ? records[index].t : nil
            records = history
            position = Double(Self.position(in: history, keeping: shown))
            loadedHours = hours
            loading = false
        }
    }

    private func selectPeak() { position = Double(Self.position(in: records, keeping: nil)) }

    /// The record nearest to the moment being looked at while the range still covers it, else the peak.
    static func position(in records: [PulseRecord], keeping time: Date?) -> Int {
        if let time, let first = records.first, time >= first.t {
            return records.indices.min { abs(records[$0].t.timeIntervalSince(time)) < abs(records[$1].t.timeIntervalSince(time)) } ?? 0
        }
        return records.indices.max { records[$0].load1 < records[$1].load1 } ?? 0
    }

    /// Records are at most five minutes apart (on battery); a longer silence means Thermo was not recording.
    static func line(_ records: [PulseRecord]) -> [HistoryChartSample] {
        HistoryChartSample.samples(records, time: \.t, maximumInterval: 360) { $0.load1 }
    }
}
