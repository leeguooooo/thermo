import CleanKit
import SwiftUI
import SystemServicesAPI
import ThermoL10n
import ThermoUI

struct ClaudeNapCard: View {
    @EnvironmentObject private var recorder: PulseRecorder
    @AppStorage(Settings.claudeNap) private var enabled = false

    @State private var sessions: [ClaudeNapPolicy.Session] = []
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Toggle(isOn: $enabled) {
                Label(tr("Sleep idle Claude sessions in Rex"), systemImage: "moon.zzz")
                    .font(Theme.sectionTitle)
            }
            .toggleStyle(.switch)
            .disabled(!recorder.sleepAvailable && !enabled)
            Text(tr("Pause idle Claude sessions after 30 minutes. Incoming messages and switching tabs wake them. Your choice overrides the session request."))
                .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(sessions) { row in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: row.name).lineLimit(1)
                            Text(verbatim: String(row.id.prefix(8)) + " · PID " + String(row.pid))
                                .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                            if row.requested {
                                Text(tr("Session requested to stay awake")).font(Theme.secondary)
                                if let until = row.expiresAt { Text(until, style: .relative).font(Theme.secondary) }
                            }
                        }
                        Spacer()
                        Picker(tr("Sleep policy"), selection: Binding(
                            get: { row.user },
                            set: { value in
                                ClaudeNapPolicy().setChoice(value, for: row.id)
                                if value == .awake, let entry = recorder.sleepingClaude.first(where: { $0.session == row.id }) {
                                    recorder.wakeClaude(entry)
                                }
                                Task { await refresh() }
                            }
                        )) {
                            Text(tr("Follow session")).tag(ClaudeNapPolicy.Choice.follow)
                            Text(tr("Always awake")).tag(ClaudeNapPolicy.Choice.awake)
                            Text(tr("Allow idle sleep")).tag(ClaudeNapPolicy.Choice.allow)
                        }.labelsHidden().fixedSize().disabled(!recorder.sleepAvailable)
                    }
                }
            } label: { Text(tr("Claude session preferences")) }
            .task(id: expanded) {
                while expanded && !Task.isCancelled {
                    await refresh()
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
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

    @MainActor private func refresh() async {
        let rows = await Task.detached(priority: .utility) { ClaudeNapPolicy().sessions() }.value
        if !Task.isCancelled { sessions = rows }
    }
}
