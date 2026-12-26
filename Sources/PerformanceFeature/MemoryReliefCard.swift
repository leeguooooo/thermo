import LocalAIUI
import ThermoUI
import AgentCore
import AppKit
import CleanKit
import SwiftUI
import ThermoL10n

/// The AI's reading of the relief plan, kept across page switches. It is the check-up's request,
/// narrowed to the memory diagnosis, and shares its consent: the same facts leave the app.
@MainActor final class MemoryReliefAdvice: ObservableObject {
    private let available: @MainActor () -> Bool
    init(available: @escaping @MainActor () -> Bool) { self.available = available }

    enum Phase: Equatable { case idle, preview, asking, failed(String) }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var report: CheckupReport?
    @Published private(set) var snapshot: CheckupSnapshot?

    func start(_ diagnosis: SlowdownDiagnosis) {
        guard available() else { return }
        guard phase != .asking else { return }
        snapshot = CheckupSnapshot(uptime: ProcessInfo.processInfo.systemUptime, diagnosis: diagnosis)
        if CheckupConsent().allowed { ask() } else { phase = .preview }
    }

    func send() {guard available() else{return};CheckupConsent().allowed = true; ask() }
    func cancel() { if phase != .asking { phase = .idle } }

    /// Offscreen snapshots only: show a saved AI answer for the diagnosis fixture without asking anyone.
    func loadFixture(answer path: String) {
        guard available(), let raw = try? String(contentsOfFile: path, encoding: .utf8),
              let diagnosis = ProcessInfo.processInfo.environment["THERMO_DIAGNOSIS_FIXTURE"]
                .flatMap({ FileManager.default.contents(atPath: $0) })
                .flatMap({ try? JSONDecoder().decode(SlowdownDiagnosis.self, from: $0) }) else { return }
        report = LocalAI.parseCheckup(raw, snapshot: CheckupSnapshot(diagnosis: diagnosis), source: "fixture")
    }

    private func ask() {
        guard available() else{return}
        guard let snapshot, let backend = LocalAIStore.shared.backend else {
            phase = .failed(tr("No AI found on this Mac.")); return
        }
        phase = .asking
        Task {
            do { let found = try await LocalAI.checkup(snapshot, using: backend); if available() { report = found }; phase = .idle }
            catch { phase = available() ? .failed(error.localizedDescription):.idle }
        }
    }

    func retire() { guard phase != .asking else{return};phase = .idle;report=nil;snapshot=nil }
    func finding(for step: MemoryReliefPlan.Step) -> CheckupFinding? {
        report?.findings.first { $0.culprit?.id == step.id }
    }
}

/// "Free memory": what can go without touching the work in progress behind one button, then the
/// apps and sessions that are the person's call, each with what acting on it costs.
struct MemoryReliefCard: View {
    /// The program rows of the Memory page, to hand an app step to the page's own quit and restart sheets.
    let programs: [MemoryProgram]
    let quit: (MachinePulse.Hog) -> Void
    let restart: (MachinePulse.Hog) -> Void
    let inspect: (String) -> Void
    let acted: () -> Void
    @ObservedObject var tools: ToolProcessesModel
    let showTools: () -> Void
    @State private var opened: Set<String> = []

    @EnvironmentObject private var recorder: PulseRecorder
    @Environment(\.performanceOperations) private var operations
    @EnvironmentObject private var pulse: SystemPulse
    @EnvironmentObject private var advice: MemoryReliefAdvice
    @ObservedObject private var ai = LocalAIStore.shared
    @State private var confirming: MemoryReliefPlan?
    @State private var working = false
    @State private var feedback: String?

    var body: some View {
        // An empty view never appears, so the triggers hang off a container that always exists.
        VStack(spacing: 0) { content }
            .onAppear {
                ai.discover()
                if recorder.diagnosis.map({ Date().timeIntervalSince($0.sampled) > 30 }) ?? true { recorder.diagnoseNow() }
            }
    }

    @ViewBuilder var content: some View {
        if let d = recorder.diagnosis, d.memoryStrain != .none || feedback != nil || tools.rescueProcesses > 0 {
            let plan = MemoryReliefPlan(d)
            if !plan.steps.isEmpty || feedback != nil || tools.rescueProcesses > 0 {
                VStack(alignment: .leading, spacing: 0) {
                    header(d, plan)
                    if advice.phase == .preview, let s = advice.snapshot { divider; preview(s) }
                    if case .failed(let why) = advice.phase { divider; note(why, symbol: "exclamationmark.triangle") }
                    if let r = advice.report, advice.phase != .preview { divider; summary(r) }
                    if tools.rescueProcesses > 0 { divider; toolsRow }
                    ForEach(rows(plan)) { step in
                        divider
                        row(step)
                    }
                    if let feedback { divider; note(feedback, symbol: "checkmark.circle") }
                }
                .background(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).fill(Theme.caution.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.caution.opacity(0.22)))
                .sheet(item: $confirming) { plan in
                    ConfirmSheet(title: tr("Free about %1$@?", MemoryFormat.string(kibibytes: plan.safeKB)),
                                 summary: tr("Only processes nobody is using are ended: tool copies whose session is gone or has been idle for over 2 hours, and leftovers whose parent exited. Each is asked to stop (SIGTERM) and forced after 5 seconds (SIGKILL). Apps and AI agent sessions are not touched."),
                                 destructive: true, heading: tr("What will run"),
                                 lines: plan.safe.flatMap { s in (s.culprit.identities ?? []).map { "kill -TERM \($0.pid)  # \(s.culprit.name)" } },
                                 detailLines: plan.safe.map { "\($0.culprit.name): \($0.culprit.evidence)" },
                                 footnote: tr("Thermo checks again right before it acts: a process whose session became active in the meantime is left alone. A session whose tool copy was ended loses that tool until it is restarted."),
                                 confirmTitle: tr("Free memory"),
                                 confirm: { confirming = nil; run(plan) }, cancel: { confirming = nil })
                }
            }
        }
    }

    var divider: some View { InspectorDivider(inset: Theme.Space.l) }

    func note(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
    }

    func header(_ d: SlowdownDiagnosis, _ plan: MemoryReliefPlan) -> some View {
        let state = tr("Free memory") + "  ·  " + d.sampled.formatted(date: .omitted, time: .standard)
        let safe = plan.safe
        let count = safe.reduce(0) { $0 + ($1.culprit.identities?.count ?? 0) }
        return HStack(alignment: .top, spacing: Theme.Space.m) {
            ZStack {
                Circle().fill(Theme.caution.opacity(0.16))
                Image(systemName: "bolt.fill").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.caution)
            }
            .frame(width: 28, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(state).font(Theme.heading).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                Text(safe.isEmpty && tools.rescueProcesses > 0
                     ? tr("Start with the left-behind tool processes: ending them interrupts nothing. The rest is yours to decide.")
                     : safe.isEmpty
                     ? tr("Nothing can be freed without interrupting something. The steps below are yours to decide, biggest first.")
                     : tr("%1$@ idle or leftover processes hold about %2$@ and can go without interrupting your work. The rest is yours to decide.",
                          String(count), MemoryFormat.string(kibibytes: plan.safeKB)))
                    .font(Theme.secondary).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Space.s)
            VStack(alignment: .trailing, spacing: Theme.Space.s) {
                if !safe.isEmpty {
                    Button(working ? tr("Freeing…") : tr("Free %1$@", MemoryFormat.string(kibibytes: plan.safeKB))) { confirming = plan }
                        .buttonStyle(PillButtonStyle(prominent: true, color: Theme.caution)).disabled(working)
                }
                if let backend = ai.backend, !renderingPreview {
                    Button {
                        advice.start(d)
                    } label: {
                        if advice.phase == .asking {
                            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text(tr("Asking…")) }
                        } else {
                            Label(advice.report == nil ? tr("Ask AI") : tr("Ask again"), systemImage: "sparkles")
                        }
                    }
                    .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(advice.phase == .asking || advice.phase == .preview)
                    .help(tr("%1$@ says for each step what it does to your work in progress. Advice only: it never ends anything.", backend.label))
                }
            }
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
    }

    func preview(_ s: CheckupSnapshot) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text(tr("Sent to %1$@", ai.backend?.label ?? "")).font(Theme.sectionTitle).foregroundStyle(Theme.textSecondary)
            ScrollView {
                Text(s.facts).font(Theme.mono).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            }.frame(maxHeight: 220)
            Text(tr("Readings, program names and project folders Thermo flagged; never file contents. The AI may pass them to the cloud model it uses."))
                .font(Theme.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(tr("Send")) { advice.send() }.buttonStyle(PillButtonStyle(prominent: true))
                Button(tr("Cancel")) { advice.cancel() }.buttonStyle(PillButtonStyle())
            }
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
    }

    func summary(_ r: CheckupReport) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            Image(systemName: "sparkles").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                .frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(r.summary).font(Theme.secondary).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(tr("AI answer · %1$@ · %2$@", r.source, AgeFormat.string(r.made)) + " · "
                     + tr("AI can be wrong. Thermo's own checks still apply when you act."))
                    .font(Theme.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
    }

    static func tag(_ tier: MemoryReliefPlan.Tier) -> (String, Color) {
        switch tier {
        case .safe: return (tr("Does not interrupt work"), Theme.good)
        case .ask: return (tr("Closes an app"), Theme.caution)
        case .manual: return (tr("Your call"), Theme.textSecondary)
        }
    }

    /// One line a step: what, what it costs, how much comes back, the button. The reasoning is one
    /// click away instead of three lines on every row.
    func row(_ step: MemoryReliefPlan.Step) -> some View {
        let c = step.culprit
        let (_, color) = Self.tag(step.tier)
        let (lead, rest) = SlowdownCulpritsCard.split(c.guidance)
        let open = opened.contains(step.id)
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(alignment: .center, spacing: Theme.Space.m) {
                Image(systemName: step.tier == .safe ? "checkmark.circle.fill" : step.tier == .ask ? "macwindow" : "terminal")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(color)
                    .frame(width: 28, alignment: .center).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(c.name).font(Theme.body.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    Text(lead).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(open ? nil : 1)
                        .fixedSize(horizontal: false, vertical: open).help(lead)
                }
                Spacer(minLength: Theme.Space.s)
                Text(MemoryFormat.string(kibibytes: c.kind == .systemDaemon ? c.memoryKB : c.freesKB)).font(Theme.body.monospacedDigit()).foregroundStyle(Theme.textPrimary).fixedSize()
                action(step)
                Button { if open { opened.remove(step.id) } else { opened.insert(step.id) } } label: {
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary).frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(tr("Details")).help(tr("Details"))
                .accessibilityValue(open ? tr("Expanded") : tr("Collapsed"))
            }
            if let f = advice.finding(for: step), !f.impact.isEmpty {
                let (verdict, tone) = AISafetyPresentation.label(f.safety)
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                    Label(tr("AI advice: %1$@", verdict), systemImage: "sparkles").font(Theme.label).foregroundStyle(tone)
                        .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(tone.opacity(0.15))).fixedSize()
                    Text(f.impact).font(Theme.secondary).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 28 + Theme.Space.m)
                if (step.tier == .safe && f.safety != .safe) || (step.tier != .safe && f.safety == .safe) {
                    Text(tr("AI advice differs from Thermo’s checks. Review the impact before acting; AI never changes which processes the button can end."))
                        .font(Theme.caption).foregroundStyle(Theme.caution).fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 28 + Theme.Space.m)
                }
            }
            if open {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    if !rest.isEmpty { Text(rest).font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true) }
                    Text(c.evidence).font(Theme.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                    if let sessions = c.sessions, !sessions.isEmpty {
                        Text(sessions.prefix(12).joined(separator: "\n")).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.leading, 28 + Theme.Space.m)
            }
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
    }

    /// Left-behind tool processes: the one row here that frees memory without anyone losing work.
    var toolsRow: some View {
        HStack(alignment: .center, spacing: Theme.Space.m) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.good)
                .frame(width: 28, alignment: .center).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(tr("%1$@ left-behind AI tool processes", String(tools.rescueProcesses))).font(Theme.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                Text(tr("Nobody is using them; no session or app is closed.")).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: Theme.Space.s)
            Text(MemoryFormat.string(kibibytes: tools.rescueKB)).font(Theme.body.monospacedDigit()).foregroundStyle(Theme.textPrimary).fixedSize()
            Button(tools.working ? tr("Stopping…") : tr("End them…")) { tools.confirmingRescue = true }
                .buttonStyle(PillButtonStyle(prominent: true, color: Theme.caution)).controlSize(.small).disabled(tools.working)
            Button { showTools() } label: {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(tr("Details")).help(tr("Details"))
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
    }

    /// Steps worth a row: a service whose pile the tools row already ends is not listed a second time.
    func rows(_ plan: MemoryReliefPlan) -> [MemoryReliefPlan.Step] {
        let covered = Set(tools.groups.filter { !$0.rescueCopies.isEmpty }.compactMap(\.hostPID))
        return plan.steps.filter { step in
            !(step.culprit.kind == .leakyParent && step.culprit.pids.contains { covered.contains($0) })
        }
    }

    /// The Memory page's own row for the app, which carries the identity its quit and restart check.
    func target(_ c: SlowdownCulprit) -> MachinePulse.Hog? {
        guard let app = c.app else { return nil }
        return programs.lazy.compactMap(\.actionTarget).first { $0.app == app && $0.quittable }
    }

    @ViewBuilder func action(_ step: MemoryReliefPlan.Step) -> some View {
        let c = step.culprit
        switch step.tier {
        case .safe:
            EmptyView()
        case .ask:
            if let h = target(c) {
                HStack(spacing: 6) {
                    Button(pulse.restarting == h.name ? tr("Restarting…") : tr("Restart")) { restart(h) }
                        .buttonStyle(PillButtonStyle(color: Theme.caution)).controlSize(.small)
                        .disabled(pulse.restarting != nil || pulse.quitting.contains(h.id))
                    Button(pulse.quitting.contains(h.id) ? tr("Stopping…") : tr("Quit")) { quit(h) }
                        .buttonStyle(PillButtonStyle()).controlSize(.small)
                        .disabled(pulse.quitting.contains(h.id) || pulse.restarting == h.name)
                }
            } else {
                Button(tr("Show processes")) { inspect(c.name) }.buttonStyle(PillButtonStyle()).controlSize(.small)
            }
        case .manual:
            if c.kind == .systemDaemon {
                // Not in the list below, which only holds this user's programs.
                if let command = c.command {
                    Button(tr("Copy command")) {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(command, forType: .string)
                    }.buttonStyle(PillButtonStyle()).controlSize(.small).help(command)
                }
            } else if c.kind != .agentSessions, let program = c.program ?? c.name.components(separatedBy: " ").first {
                Button(tr("Show processes")) { inspect(program) }.buttonStyle(PillButtonStyle()).controlSize(.small)
            } else if c.kind == .agentSessions, let program = programs.first(where: { p in
                p.contexts.contains { h in h.pids.contains { c.pids.contains($0) } }
            }) {
                // Sessions are ended one at a time, by hand, in the list below.
                Button(tr("Show processes")) { inspect(program.name) }.buttonStyle(PillButtonStyle()).controlSize(.small)
            } else if let command = c.command {
                Button(tr("Copy command")) {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(command, forType: .string)
                }.buttonStyle(PillButtonStyle()).controlSize(.small)
            }
        }
    }

    func run(_ plan: MemoryReliefPlan) {
        guard let operation = operations.begin() else { feedback = tr("This feature is switched off."); return }
        working = true; feedback = nil
        let confirmed = plan.safeIdentities
        recorder.diagnoseFresh(onSkipped: {
            DispatchQueue.main.async {
                operations.end(operation)
                working = false; feedback = tr("This feature is switched off.")
            }
        }) { fresh, processes in
            // Off the recorder's queue: waiting for processes to stop must not hold up its ticks.
            DispatchQueue.global(qos: .userInitiated).async {
                let targets = MemoryRelief.targets(confirmed: confirmed, fresh: fresh)
                let outcome = MemoryRelief.end(targets, skipped: confirmed.count - targets.count, live: processes)
                DispatchQueue.main.async {
                    operations.end(operation)
                    working = false; feedback = outcome.summary
                    recorder.diagnoseNow()
                    acted()
                }
            }
        }
    }
}

extension MemoryReliefPlan: Identifiable {
    public var id: String { steps.map(\.id).joined(separator: "|") }
}
