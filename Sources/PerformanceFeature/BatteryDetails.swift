import ThermoUI
import IOKit.ps
import SwiftUI
import ThermoKit
import ThermoL10n

struct BatteryDetails: View {
    let battery: BatteryInfo
    let fahrenheit: Bool
    var adapterWatts: Int? = BatteryDetails.adapterWatts()

    /// The rating of the connected power adapter, as macOS reports it.
    static func adapterWatts() -> Int? {
        guard let details = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any],
              let watts = details[kIOPSPowerAdapterWattsKey] as? Int, watts > 0 else { return nil }
        return watts
    }

    static var labels: [String] { [tr("Battery"), tr("Charge"), tr("Battery health"), tr("Cycle count"), tr("Power source"), tr("Temperature"), tr("Voltage"), tr("Current"), tr("Power")] }
    static func matches(query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || labels.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    var rows: [(String, String)] {
        [
            (tr("Charge"), battery.percent.map { String(format: "%.0f%%", $0) } ?? "—"),
            (tr("Battery health"), battery.health.map { String(format: "%.0f%%", $0 * 100) } ?? "—"),
            (tr("Cycle count"), battery.cycleCount.map(String.init) ?? "—"),
            (tr("Power source"), battery.externalPower ? tr("Power adapter") + (adapterWatts.map { " · \($0) W" } ?? "") : tr("On battery")),
            (tr("Temperature"), tempText(battery.temperature, fahrenheit: fahrenheit)),
            (tr("Voltage"), battery.voltage.map { String(format: "%.2f V", $0) } ?? "—"),
            (tr("Current"), battery.amperage.map { String(format: "%+.2f A", $0) } ?? "—"),
            (tr("Power"), battery.power.map { String(format: "%+.1f W", $0) } ?? "—"),
        ]
    }

    var body: some View {
        let rows = self.rows
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Battery")) {
                if battery.charging {
                    Label(tr("Charging"), systemImage: "bolt.fill").font(Theme.caption).foregroundStyle(Theme.good)
                }
            }
            InspectorPanel {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: Theme.Space.l, alignment: .leading)],
                          alignment: .leading, spacing: Theme.Space.m) {
                    ForEach(rows, id: \.0) { row in
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            Text(row.0).font(Theme.label).foregroundStyle(Theme.textSecondary)
                            Text(row.1).font(Theme.figure(.large)).foregroundStyle(Theme.textPrimary)
                                .contentTransition(.numericText()).lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(Theme.Space.l)
            }
        }
    }
}
