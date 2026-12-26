import SwiftUI
import ThermoKit
import ThermoL10n
import ThermoUI

/// How fast and how busy each kind of core is. Nothing is drawn where the chip does not tell.
struct CoreSpeedSection: View {
    @Environment(\.windowSamplingActive) private var visible
    @State private var speed: CoreSpeed?

    var body: some View {
        // The group keeps the task running while there is nothing to show yet.
        VStack(spacing: 0) { if let speed { CoreSpeedPanel(speed: speed) } }
            .task(id: visible) {
                guard visible else { return }
                let reader = await Task.detached(priority: .utility) { CoreSpeedReader() }.value
                guard await reader.available else { return }
                while !Task.isCancelled {
                    let next = await reader.read()
                    guard !Task.isCancelled else { return }
                    if let next { speed = next }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
    }
}

struct CoreSpeedPanel: View {
    let speed: CoreSpeed

    static func clock(_ cluster: CoreSpeed.Cluster) -> String {
        guard let now = cluster.gigahertz else { return tr("Idle") }
        return String(format: "%.1f / %.1f GHz", now, cluster.top)
    }
    var body: some View {
        InspectorPanel {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                HStack(spacing: Theme.Space.s) {
                    Text(tr("Core speed")).font(Theme.rowTitle)
                    InfoButton(text: tr("Average clock while the cores had work, next to the highest clock of this chip. macOS sends light and background work to the efficiency cores and lowers the clock when little is asked of a core or the chip gets hot."))
                    Spacer()
                }
                row(speed.fastName == "Super" ? tr("Super cores") : tr("Performance cores"), speed.performance)
                row(tr("Efficiency cores"), speed.efficiency)
            }.padding(16)
        }
    }
    private func row(_ name: String, _ cluster: CoreSpeed.Cluster) -> some View {
        HStack(spacing: Theme.Space.m) {
            Text(name).font(Theme.secondary).foregroundStyle(Theme.textPrimary).frame(width: 110, alignment: .leading)
            ProgressView(value: min(1, max(0, cluster.busy))).progressViewStyle(.linear).tint(Theme.accent)
            Text(tr("%1$@ busy", String(format: "%.0f%%", cluster.busy * 100))).font(Theme.secondary.monospacedDigit())
                .foregroundStyle(Theme.textSecondary).frame(width: 84, alignment: .trailing)
            Text(Self.clock(cluster)).font(Theme.secondary.monospacedDigit())
                .foregroundStyle(cluster.gigahertz == nil ? Theme.textTertiary : Theme.textPrimary).frame(width: 110, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
