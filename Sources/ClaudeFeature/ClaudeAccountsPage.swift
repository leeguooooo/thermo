import ThermoUI
import NativeFeatureAPI
import AgentDoctor
import AppKit
import SwiftUI
import ThermoL10n

@MainActor
final class ClaudeAccountsModel: ObservableObject {
    let work=FeatureTasks()
    private let profilesService:ClaudeProfiles
    init(enabled:@escaping ()->Bool = {true},profiles:ClaudeProfiles = ClaudeProfiles()) {work.enabled=enabled;profilesService=profiles}
    func stopFeature(){work.stop()}
    func finishFeatureStop() async {await work.finish();profiles=[];loaded=false;refreshing=false;refreshAfterRead=false;notice=nil}
    @Published private(set) var profiles: [ClaudeProfile] = []
    @Published private(set) var loaded = false
    @Published private(set) var refreshing = false
    private var refreshAfterRead = false
    @Published var notice: String?

    func refresh(afterChange: Bool = false) {
        guard work.acceptsWork else { return }
        if refreshing {
            if afterChange { refreshAfterRead = true }
            return
        }
        refreshing = true
        let service=profilesService
        work.run(priority:.userInitiated, onSkipped: { [weak self] in self?.refreshing = false }) {
            let list=service.list()
            await MainActor.run {
                guard self.work.acceptsWork else{return}
                self.refreshing = false
                if self.refreshAfterRead {
                    self.refreshAfterRead = false
                    self.refresh()
                } else {
                    self.profiles = list
                    self.loaded = true
                }
            }
        }
    }
    func create(name: String) -> String? {
        guard work.acceptsWork else{return tr("This feature is switched off.")}
        do {
            let profile = try profilesService.create(name: name)
            open(profile)
            refresh(afterChange: true)
            return nil
        } catch ClaudeProfileError.exists {
            return tr("That name is already in use.")
        } catch ClaudeProfileError.invalidName {
            return tr("Use lowercase letters, digits, - and _.")
        } catch {
            return error.localizedDescription
        }
    }

    /// A `.command` file opens in the user's terminal without asking for Automation access.
    func open(_ profile: ClaudeProfile) {
        guard work.acceptsWork else{return}
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-claude-\(profile.name).command")
        do {
            try Data("#!/bin/zsh -il\nrm -f \"$0\"\n\(profile.launchCommand)\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            if !NSWorkspace.shared.open(file) { notice = String(format: tr("Couldn’t open Terminal: %@"), profile.name) }
        } catch {
            notice = String(format: tr("Couldn’t open Terminal: %@"), error.localizedDescription)
        }
    }

    func copy(_ profile: ClaudeProfile) {
        guard work.acceptsWork else{return}
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(profile.launchCommand, forType: .string)
    }
}

struct ClaudeAccountsPage: View {
    @ObservedObject var model: ClaudeAccountsModel
    @State private var creating = false

    var body: some View {
        WindowPage(title: tr("Claude accounts"), subtitle: tr("Each account keeps its own sign-in and history. Choose which one a new terminal runs."), trailing: {
            HStack(spacing: Theme.Space.s) {
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise").glyphTarget() }
                    .buttonStyle(.borderless).disabled(model.refreshing)
                    .help(tr("Refresh")).accessibilityLabel(tr("Refresh"))
                Button { creating = true } label: { Label(tr("New account"), systemImage: "plus") }
                    .buttonStyle(PillButtonStyle(prominent: true)).controlSize(.small)
            }
        }) {
            if let notice = model.notice { NoticeBanner(text: notice) { model.notice = nil } }
            if !model.loaded {
                SkeletonList(rows: 2)
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    SectionHeader(title: tr("Accounts")) {
                        Text(String(model.profiles.count)).font(Theme.caption.monospacedDigit())
                            .foregroundStyle(Theme.textTertiary)
                    }
                    InspectorPanel {
                        ForEach(Array(model.profiles.enumerated()), id: \.element.id) { index, profile in
                            if index > 0 { InspectorDivider(inset: 64) }
                            ClaudeAccountCard(profile: profile, open: { model.open(profile) }, copy: { model.copy(profile) })
                        }
                    }
                }
            }
            Label(tr("Your own accounts only. Thermo never reads sign-in tokens, and changes nothing about your location or device."), systemImage: "lock")
                .font(Theme.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { model.refresh() }
        // Signing in happens in Terminal; coming back must not still say "Not signed in".
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh() }
        .sheet(isPresented: $creating) { NewClaudeAccountSheet(model: model, done: { creating = false }) }
    }
}

private struct ClaudeAccountCard: View {
    let profile: ClaudeProfile
    let open: () -> Void
    let copy: () -> Void

    var signedOut: Bool { profile.signedIn == false }
    var title: String { profile.email ?? (profile.isDefault ? tr("Default") : profile.name) }
    /// Claude names a personal organization after the email, which says nothing twice.
    var organization: String? {
        guard let name = profile.organization, let email = profile.email, !name.contains(email) else { return nil }
        return name
    }
    var detail: String {
        var parts: [String] = []
        if profile.email != nil { parts.append(profile.isDefault ? tr("Default") : profile.name) }
        if let organization { parts.append(organization) }
        if signedOut { parts.append(tr("Not signed in")) }
        else if profile.signedIn == nil { parts.append(tr("Sign-in unknown")) }
        return parts.joined(separator: " · ")
    }
    var dot: Color { profile.liveSessions > 0 ? .green : signedOut ? Theme.caution : Theme.textTertiary }

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            ZStack(alignment: .bottomTrailing) {
                Text(String(title.prefix(1)).uppercased())
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Theme.surfaceRaised))
                Circle().fill(dot).frame(width: 9, height: 9).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                if !detail.isEmpty { Text(detail).font(Theme.secondary).foregroundStyle(Theme.textSecondary).lineLimit(1) }
            }
            Spacer(minLength: Theme.Space.m)
            if profile.liveSessions > 0 {
                Text(String(format: tr("%@ running"), String(profile.liveSessions)))
                    .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary).fixedSize()
            }
            Button(action: copy) { Image(systemName: "doc.on.doc").glyphTarget() }
                .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                .help(tr("Copy command")).accessibilityLabel(tr("Copy command"))
            Button(signedOut ? tr("Sign in") : tr("Open in Terminal"), action: open)
                .buttonStyle(PillButtonStyle()).controlSize(.small).fixedSize()
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
    }
}

private struct NewClaudeAccountSheet: View {
    @ObservedObject var model: ClaudeAccountsModel
    let done: () -> Void
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text(tr("New account")).font(Theme.rowTitle)
            TextField(tr("Name"), text: $name).textFieldStyle(.roundedBorder).onSubmit(create)
            Text(error ?? tr("Lowercase letters, digits, - and _. Sign in on first start."))
                .font(Theme.secondary).foregroundStyle(error == nil ? Theme.textSecondary : Theme.danger)
            HStack {
                Spacer()
                Button(tr("Cancel"), action: done).keyboardShortcut(.cancelAction)
                Button(tr("Create and open"), action: create).keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }
        .padding(Theme.Space.l).frame(width: 340)
    }

    func create() {
        error = model.create(name: name)
        if error == nil { done() }
    }
}
