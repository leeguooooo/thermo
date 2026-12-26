import CleanKit
import SwiftUI
import ThermoL10n
import ThermoUI

/// How tight the disk is, judged the same way on every disk page: by what is left, not only by percentage.
enum DiskSpaceLevel: Equatable {
    case enough, low, critical

    init(free: Int64, capacity: Int64) {
        if free < MachinePulse.diskCriticalBytes { self = .critical }
        else if free < MachinePulse.diskLowBytes || (capacity > 0 && Double(free) / Double(capacity) < 0.05) { self = .low }
        else { self = .enough }
    }
}

struct DiskReview: View {
    let availability: @MainActor () -> Bool
    let showMap: (() -> Void)?
    @Environment(\.windowSamplingActive) private var visible
    typealias Sample = ProcessDiskActivity.Sample
    @State private var sample: Sample?
    @State private var rates: ProcessDiskActivity?
    @State private var before: Sample?
    @State private var oldValues: [String] = []
    @State private var expanded = true

    static func speed(_ bytes: Double?) -> String {
        bytes.map { String(format: "%.1f", $0 / 1_048_576) } ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let sample {
                if let disk = sample.volume {
                    summary(sample, disk)
                    let used = 1 - Double(disk.availableBytes) / Double(max(1, disk.capacityBytes))
                    HStack {
                        Text(tr("%1$@ free of %2$@ on this Mac", ByteFormat.string(disk.availableBytes), ByteFormat.string(disk.capacityBytes)))
                            .font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text(tr("Used") + "  " + String(format: "%.1f%%", used * 100))
                            .font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    }
                    ProgressView(value: min(1, max(0, used))).progressViewStyle(.linear)
                        .tint(DiskSpaceLevel(free: disk.availableBytes, capacity: disk.capacityBytes) == .enough ? Theme.accent : Theme.caution).accessibilityHidden(true)
                }
                else { NoticeBanner(text: tr("Disk space reading is unavailable")) }
                HStack {
                    Button { expanded.toggle() } label: {
                        Label(tr("Process activity"), systemImage: expanded ? "chevron.up" : "chevron.down")
                    }.buttonStyle(PillButtonStyle())
                    if !expanded, let top = rates?.readers.first {
                        Text(top.name + "  ·  " + Self.speed(top.input + top.output) + " MiB/s")
                            .font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    Spacer()
                    if let showMap {
                        Button(action: showMap) {
                            Label(tr("Space map"), systemImage: "rectangle.split.2x2")
                        }.buttonStyle(PillButtonStyle())
                    }
                }
                if expanded { activityRows }
            } else { SkeletonList(rows: 2) }
        }
        .task(id: visible) {
            guard visible else { return }
            var prior: Sample?
            while !Task.isCancelled && availability() {
                let next = await Task.detached(priority: .utility) { Sample.read() }.value
                guard !Task.isCancelled, availability() else { break }
                rates = prior.flatMap { ProcessDiskActivity(from: $0, to: next) }
                sample = next
                prior = next
                do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { break }
            }
        }
    }

    func summary(_ now: Sample, _ disk: DiskSpaceSnapshot) -> some View {
        let free = disk.availableBytes
        let level = DiskSpaceLevel(free: free, capacity: disk.capacityBytes)
        let critical = level == .critical, low = level != .enough
        let values = [ByteFormat.string(free), Self.speed(rates?.input), Self.speed(rates?.output)]
        let change = DiskSpaceObservation(before: before?.volume, after: disk).availableChangeBytes
        let note = low ? tr("Review large folders first. Moving files to Trash may not free space immediately.")
                       : tr("Space is available. Heavy reads or writes alone do not prove a disk bottleneck.")
        let delta = change.map { tr("Free space change: %1$@.", ($0 >= 0 ? "+" : "−") + ByteFormat.string(abs($0))) }
        return ResourceReview("internaldrive", tone: critical ? Theme.danger : low ? Theme.caution : Theme.good,
                              title: critical ? tr("Very little free space") : low ? tr("Limited free space") : tr("Disk space is sufficient"),
                              detail: [delta, note, tr("Rates cover readable processes for this user across volumes.")].compactMap { $0 }.joined(separator: " "),
                              metrics: [.init(tr("Free now"), values[0]), .init(tr("Read · MiB/s"), values[1]),
                                        .init(tr("Write · MiB/s"), values[2])],
                              sampled: now.at, mark: before?.at, previous: oldValues) {
            if before != nil { before = nil; oldValues = [] }
            else { before = now; oldValues = values }
        }
    }

    var activityRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let rates {
                if !rates.readers.isEmpty {
                    HStack {
                        Text(tr("Process activity"))
                        Spacer()
                        Text("↓ " + tr("Read · MiB/s") + "     ↑ " + tr("Write · MiB/s"))
                    }.font(Theme.caption).foregroundStyle(Theme.textSecondary)
                }
                if rates.readers.isEmpty { Text(tr("No measured transfers in this sample.")) }
                ForEach(rates.readers.prefix(3)) { row in
                    HStack {
                        Text(row.name).font(Theme.rowTitle)
                        Text("PID " + String(row.id)).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text(Self.speed(row.input)).frame(width: 85, alignment: .trailing)
                        Text(Self.speed(row.output)).frame(width: 85, alignment: .trailing)
                    }.font(Theme.secondary.monospacedDigit())
                }
            } else { Text(tr("Waiting for the next reading…")) }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).glass()
    }
}
