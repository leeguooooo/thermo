import SwiftUI
import ThermoKit
import ThermoL10n
import ThermoUI

/// Which part of the chip is at work, told by the power it draws.
struct ChipPowerSection: View {
    let power: ChipPower

    static func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || [tr("Chip power"), tr("Power"), "CPU", "GPU", "ANE", tr("Neural Engine"), tr("Memory")]
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }
    static func rows(_ power: ChipPower) -> [(String, Double)] {
        [("CPU", power.cpu), ("GPU", power.gpu), (tr("Neural Engine"), power.neuralEngine), (tr("Memory"), power.memory)]
            .compactMap { name, value in value.map { (name, $0) } }
    }
    /// Reads until the task is cancelled, that is while the page is on screen.
    @MainActor static func watch(_ update: (ChipPower) -> Void) async {
        let reader = await Task.detached(priority: .utility) { ChipPowerReader() }.value
        guard await reader.available else { return }
        while !Task.isCancelled {
            let next = await reader.read()
            guard !Task.isCancelled else { return }
            if let next { update(next) }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Chip power")) {
                InfoButton(text: tr("Measured by macOS, averaged over two seconds. The Neural Engine draws power only while a program runs a model on it; many local models use the GPU instead."))
            }
            InspectorPanel {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: Theme.Space.l, alignment: .leading)],
                          alignment: .leading, spacing: Theme.Space.m) {
                    ForEach(Self.rows(power), id: \.0) { row in
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            Text(row.0).font(Theme.label).foregroundStyle(Theme.textSecondary)
                            Text(String(format: "%.1f W", row.1)).font(Theme.figure(.large))
                                .foregroundStyle(row.1 >= 0.05 ? Theme.textPrimary : Theme.textTertiary).contentTransition(.numericText())
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .accessibilityElement(children: .combine)
                    }
                }.padding(Theme.Space.l)
            }
        }
    }
}
