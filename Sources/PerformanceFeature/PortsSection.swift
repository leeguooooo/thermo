import SwiftUI
import ThermoKit
import ThermoL10n
import ThermoUI

/// One line per charging or USB-C port: what is connected, how fast, and what the charger gives.
struct PortsSection: View {
    let ports: [PortStatus]

    static func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || [tr("Ports"), "USB-C", "MagSafe", tr("Charger")].contains { $0.localizedCaseInsensitiveContains(query) }
    }
    static func title(_ port: PortStatus) -> String { port.isUSB ? "\(port.kind) \(port.number)" : port.kind }

    static func summary(_ port: PortStatus) -> String {
        guard port.connected else { return tr("Nothing connected") }
        var parts: [String] = []
        switch port.link {
        case .thunderbolt: parts.append(tr("Thunderbolt or USB4"))
        case .usb3: parts.append(tr("USB 3, 5 Gb/s or faster"))
        case .usb2: parts.append(tr("USB 2, up to 480 Mb/s"))
        case .none: break
        }
        if port.display { parts.append(tr("Display connected")) }
        if let power = port.power { parts.append(tr("Charger gives up to %1$@", watts(power))) }
        // USB-C reports a cable without data or power the same way whatever is at its other end.
        return parts.isEmpty ? tr("Connected, no data or charging") : parts.joined(separator: " · ")
    }
    /// Only where the reading supports it; a keyboard is fine at USB 2.
    static func note(_ port: PortStatus) -> String? {
        if port.link == .usb2, port.supportsFast, !port.display {
            return tr("Fine for a keyboard, mouse or phone. A drive that should be faster needs a USB 3 or Thunderbolt cable.")
        }
        guard port.offers.count > 1 else { return nil }
        return tr("The charger offers %1$@.", port.offers.map { "\(number($0.volts)) V × \(number($0.amps)) A" }.joined(separator: ", "))
    }
    private static func number(_ value: Double) -> String { String(format: "%g", (value * 100).rounded() / 100) }
    private static func watts(_ power: PortStatus.Power) -> String {
        "\(Int(power.watts.rounded())) W (\(number(power.volts)) V × \(number(power.amps)) A)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Ports"))
            InspectorPanel {
                VStack(spacing: 0) {
                    ForEach(ports) { port in
                        if port.id != ports.first?.id { Rectangle().fill(Theme.hairline).frame(height: 1) }
                        row(port)
                    }
                }
            }
        }
    }
    /// Reads every few seconds until the task is cancelled, that is while the page is on screen.
    @MainActor static func watch(_ update: ([PortStatus]) -> Void) async {
        while !Task.isCancelled {
            let next = await Task.detached(priority: .utility) { PortStatus.read() }.value
            // A Mac without these entries never gains them while running.
            guard !Task.isCancelled, !next.isEmpty else { return }
            update(next)
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }
    private func row(_ port: PortStatus) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
            Image(systemName: port.power != nil ? "bolt.fill" : port.display ? "display" : port.connected ? "cable.connector" : "circle.dashed")
                .foregroundStyle(port.connected ? Theme.accent : Theme.textTertiary).frame(width: 20).accessibilityHidden(true)
            Text(Self.title(port)).font(Theme.rowTitle).frame(width: 96, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.summary(port)).font(Theme.body).foregroundStyle(port.connected ? Theme.textPrimary : Theme.textTertiary)
                if let note = Self.note(port) { Text(note).font(Theme.caption).foregroundStyle(Theme.textSecondary) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
        .accessibilityElement(children: .combine)
    }
}
