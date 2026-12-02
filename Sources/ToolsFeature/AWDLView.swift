import ToolsControlAPI
import ThermoUI
import AppKit
import AgentCore
import CleanKit
import SwiftUI
import ThermoKit
import ThermoL10n

struct AWDLBackend: Sendable {
    var read: @Sendable () async throws -> AWDLSessionState
    var begin: @Sendable (Int,String) async throws -> Void
    var end: @Sendable () async throws -> Void
    var reset: @Sendable () -> Void
    var record: @Sendable (String,String,String?) -> Void = { _,_,_ in }
    var flush: @Sendable () async -> Void = {}
    static func live() -> Self {
        // Dedicated connection: a fan-query timeout must not close this session.
        let client=HelperClient()
        let history=DispatchQueue(label:"dev.thermo.awdl.history",qos:.utility)
        return .init(read:{ try await client.awdlState() },begin:{ try await client.beginAWDL(seconds:$0,sessionID:$1) },
                     end:{ try await client.endAWDL() },reset:{ client.reset() },record:{ action,status,detail in
            let entry=OperationRecord(feature:"network",action:action,items:[.init(target:"awdl0",status:status,detail:detail)])
            history.async { OperationJournal.record(entry) }
        },flush:{ await withCheckedContinuation { continuation in history.async { continuation.resume() } } })
    }
}

@MainActor final class AWDLModel: ObservableObject {
    static let shared=AWDLModel()
    @Published private(set) var state: AWDLSessionState?
    @Published private(set) var busy=false
    @Published private(set) var issue: String?
    @Published private(set) var quitRequested=false
    private var sessionID: String?
    private var viewers=0
    private var poll: Task<Void,Never>?
    private let backend: AWDLBackend
    private let exit: @MainActor () -> Void
    // The CLI wording ("helper unavailable: …  Install it with: thermo helper install") is not for this window.
    private func failure(_ error: Error) -> String {
        if case .helperUnavailable? = error as? FanControlError { return tr("Could not connect to the system helper") }
        return (error as? FanControlError)?.description ?? error.localizedDescription
    }
    init(backend: AWDLBackend = .live(),exit: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }) {
        self.backend=backend;self.exit=exit
    }
    deinit { poll?.cancel();backend.reset() }
    var needsQuitRecovery: Bool { sessionID != nil }
    var lostSessionConnection: Bool { sessionID != nil && state?.phase == .active && state?.sessionID == sessionID && state?.ownedByCaller == false }
    var canStart: Bool { !busy && sessionID == nil && state?.phase == .idle && state?.interfaceQueryComplete == true && state?.interface != nil }
    var canStop: Bool { !busy && (sessionID != nil || state?.phase == .recovering || state?.phase == .blocked || state?.ownedByCaller == true) }
    func open() { viewers+=1;refresh() }
    func close() { viewers=max(0,viewers-1);updatePolling() }
    func refresh() {
        guard !busy else { return };busy=true;issue=nil
        let canBeginQuitRecovery = !quitRequested
        Task { await readLatest();finish(allowStop:canBeginQuitRecovery) }
    }
    func start(seconds: Int) {
        guard canStart,(60...3600).contains(seconds) else { return }
        let id=UUID().uuidString;sessionID=id;busy=true;issue=nil
        Task {
            do { try await backend.begin(seconds,id);backend.record("awdlBegin","done",nil) }
            catch {
                if error is AWDLClientError { sessionID=nil }
                issue=failure(error)
                backend.record("awdlBegin","failed",issue)
            }
            await readLatest();finish(allowStop:true)
        }
    }
    func stop() {
        guard canStop else { return };busy=true;issue=nil
        Task {
            do { try await backend.end() } catch { issue=failure(error);backend.record("awdlRestore","failed",issue) }
            await readLatest();finish(allowStop:false)
        }
    }
    /// The feature was switched off: restore AWDL if this app paused it, then wait for the readback.
    func releaseForSwitchOff() async {
        while busy { try? await Task.sleep(nanoseconds:100_000_000) }
        if needsQuitRecovery { stop() }
        let end=ProcessInfo.processInfo.systemUptime+20
        while busy || needsQuitRecovery,ProcessInfo.processInfo.systemUptime < end {
            try? await Task.sleep(nanoseconds:100_000_000)
        }
        await backend.flush()
        viewers=0;poll?.cancel();poll=nil
    }
    /// Returns true to cancel normal termination while recovery is unconfirmed.
    func requestQuit() -> Bool {
        if quitRequested { return true }
        guard needsQuitRecovery else { return false }
        quitRequested=true
        if !busy { stop() }
        return true
    }
    private func readLatest() async {
        do {
            let value=try await backend.read();state=value
            let previous=sessionID
            if value.phase == .active,value.ownedByCaller { sessionID=value.sessionID }
            else if value.phase == .idle || (value.phase == .active && value.sessionID != sessionID) { sessionID=nil }
            if previous != nil,sessionID == nil { backend.record("awdlRestore","done",value.lastEndReason) }
        } catch { state=nil;issue=failure(error) }
    }
    private func finish(allowStop: Bool) {
        busy=false
        if quitRequested,sessionID == nil {
            busy=true;updatePolling()
            Task { await backend.flush();busy=false;quitRequested=false;exit() }
            return
        }
        if quitRequested,allowStop { stop();return }
        updatePolling()
    }
    private var shouldPoll: Bool {
        sessionID != nil || (viewers > 0 && state.map { $0.phase != .idle } == true)
    }
    private func updatePolling() {
        guard shouldPoll else { poll?.cancel();poll=nil;return }
        guard poll == nil else { return }
        poll=Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds:1_000_000_000) } catch { return }
                guard let model=self else { return }
                guard model.shouldPoll else { model.poll=nil;return }
                if !model.busy {
                    let canBeginQuitRecovery = !model.quitRequested
                    model.busy = true
                    await model.readLatest()
                    model.finish(allowStop: canBeginQuitRecovery)
                }
            }
        }
    }
}

struct AWDLButton: View {
    @ObservedObject private var model=AWDLModel.shared
    var body: some View {
        Button { ToolsHost.showPanel(.lowLatency) } label: {
            FeatureRow(title: tr("Network low latency"), symbol: "network",
                       status: model.needsQuitRecovery ? tr(model.state?.phase == .active ? "On" : "Check recovery") : nil,
                       statusColor: Theme.caution, active: model.state?.phase == .active)
        }
        .buttonStyle(.plain)
    }
}

struct AWDLPanel: View {
    @ObservedObject var model: AWDLModel
    @Environment(\.dismiss) private var dismiss
    @State private var seconds=300
    var configureHelper: () -> Void = { ToolsHost.installHelper() }
    var body: some View {
        ToolSheet(title: tr("Network low latency"), symbol: "network",
                  summary: tr("Temporarily pauses AWDL. AirDrop and other peer-to-peer features may be unavailable until the session ends.")) {
            ToolGroup {
                if let state=model.state {
                    Text(status(state)).font(Theme.rowTitle.weight(.semibold))
                    if state.phase == .active,let remaining=state.remainingSeconds {
                        Text(tr("Exits in %1$@ seconds",String(remaining))).monospacedDigit()
                    }
                    if let interface=state.interface {
                        Text(tr(interface.up ? "Observed AWDL interface: up" : "Observed AWDL interface: down")).font(Theme.caption)
                    } else { Text(tr(state.interfaceQueryComplete ? "AWDL is not present on this Mac." : "The AWDL interface could not be verified.")).font(Theme.caption).foregroundStyle(Theme.caution) }
                    if let error=state.error { Text(tr(error)).font(Theme.caption).foregroundStyle(Theme.caution) }
                    if model.lostSessionConnection { Text(tr("The session connection was lost. Its recovery still needs confirmation.")).font(Theme.caption).foregroundStyle(Theme.caution) }
                    else if state.phase == .active,!state.ownedByCaller { Text(tr("Another Thermo process is using this mode.")).font(Theme.caption).foregroundStyle(Theme.textTertiary) }
                    if state.phase == .idle,let reason=endedReason(state.lastEndReason) { Text(reason).font(Theme.caption).foregroundStyle(Theme.textTertiary) }
                } else {
                    Text(tr("AWDL session state is unknown.")).foregroundStyle(Theme.caution)
                    Button(tr("Set up or update Thermo's helper"),action:configureHelper)
                }
                if let issue=model.issue,issue != model.state?.error { Text(tr(issue)).font(Theme.caption).foregroundStyle(Theme.caution) }
                if model.quitRequested {
                    Text(tr(model.needsQuitRecovery ? "Waiting for AWDL recovery before quitting. Retry recovery if it remains unconfirmed." : "Finishing exit preparation…"))
                        .font(Theme.secondary).foregroundStyle(Theme.caution)
                }
            }
            Picker(tr("Duration"), selection: $seconds) {
                ForEach([60,300,900,1800,3600], id: \.self) { Text(trCount($0/60, "%1$@ minute", "%1$@ minutes")).tag($0) }
            }.disabled(!model.canStart)
            Text(tr("The previous interface state is restored when you stop, the time expires or this app disconnects. Recovery must be confirmed before normal exit."))
                .font(Theme.caption).foregroundStyle(.secondary)
        } actions: {
            ToolRefreshButton(busy: model.busy, action: model.refresh)
            if model.busy { ProgressView().controlSize(.small) }
            Spacer()
            Button(tr("Close")) { dismiss() }.buttonStyle(.borderless).keyboardShortcut(.cancelAction)
            if model.needsQuitRecovery || model.state?.phase == .blocked || model.state?.phase == .recovering {
                Button(action: model.stop) { Label(tr("Stop and restore"), systemImage: "arrow.uturn.backward") }
                    .buttonStyle(PillButtonStyle()).disabled(!model.canStop)
            } else {
                Button { model.start(seconds: seconds) } label: {
                    Label(tr("Start low latency"), systemImage: "play.fill")
                }
                    .buttonStyle(PillButtonStyle(prominent: true)).disabled(!model.canStart)
            }
        }
            .onAppear { model.open() }.onDisappear { model.close() }
    }
    private func status(_ state: AWDLSessionState) -> String {
        switch state.phase {
        case .idle: return tr("No low-latency session is active.")
        case .active: return tr(state.interface?.up == false && state.interfaceQueryComplete ? "Low-latency session active" : "Session requested; interface state needs verification")
        case .recovering: return tr("Restoring the previous AWDL state…")
        case .blocked: return tr("AWDL recovery must be checked.")
        }
    }
    private func endedReason(_ reason: String?) -> String? {
        switch reason {
        case "expired": return tr("The session time elapsed; the previous interface state was restored.")
        case "interfaceReplaced": return tr("The original interface changed. The old session ended without changing the new interface.")
        case "bootChanged": return tr("The Mac restarted; the previous session was not resumed.")
        default: return nil
        }
    }
}
