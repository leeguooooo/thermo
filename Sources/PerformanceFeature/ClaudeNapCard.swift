import CleanKit
import SwiftUI
import SystemServicesAPI
import ThermoL10n
import ThermoUI

struct ClaudeNapCard: View {
    @EnvironmentObject private var recorder: PulseRecorder
    @AppStorage(Settings.claudeNap) private var enabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Toggle(isOn: $enabled) {
                Label(tr("Sleep idle Claude sessions in Rex"), systemImage: "moon.zzz")
                    .font(Theme.sectionTitle)
            }
            .toggleStyle(.switch)
            .disabled(!recorder.sleepAvailable && !enabled)
            Text(tr("After 30 minutes idle, pause Claude in background tabs started directly by Rex. Switch back or wake one here. Connections may time out."))
                .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
            if enabled && recorder.sleepingClaude.isEmpty {
                Text(recorder.rexUnavailable ? tr("Rex unavailable. Sessions stay awake.") : tr("No sleeping sessions"))
                    .font(Theme.secondary)
            }
            ForEach(recorder.sleepingClaude) { entry in
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.title).font(Theme.rowTitle).lineLimit(1)
                        Text(verbatim: entry.pane.label + " · PID " + String(entry.process.pid))
                            .font(Theme.secondary).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    Spacer()
                    Text(entry.since, style: .relative).font(Theme.secondary)
                    Button(tr("Wake session")) { recorder.wakeClaude(entry) }
                        .buttonStyle(PillButtonStyle())
                }
            }
        }
        .padding(Theme.Space.l)
        .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.surface))
    }
}
