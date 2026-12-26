import ThermoUI
import AppKit
import MenuBarCore
import SwiftUI
import ThermoL10n
import UniformTypeIdentifiers

@MainActor final class MenuBarManagerPanel: NSWindowController, NSWindowDelegate {
    private let model: MenuBarManager
    private let closeHostMenuPanel:@MainActor ()->Void
    init(model: MenuBarManager,closeHostMenuPanel:@escaping @MainActor ()->Void = {}) {
        self.closeHostMenuPanel=closeHostMenuPanel
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 740),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = tr("Manage menu bar")
        window.minSize = NSSize(width: 760, height: 620)
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: MenuBarManagerView(model: model).preferredColorScheme(.dark))
        content.sizingOptions = []
        window.contentView = content
        super.init(window: window)
        window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    func show() {
        guard model.featureOn else { return }
        closeHostMenuPanel()
        model.setPanelOpen(true)
        if window?.isVisible != true { window?.center() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) { model.setPanelOpen(false) }
}

struct MenuBarManagerView: View {
    @ObservedObject var model: MenuBarManager
    @State private var query = ""
    @State private var showingOptions = false
    @State private var selected: Set<String> = []
    @State private var reviewing: MenuBarMovePlan?
    @State private var moveNotice: String?
    /// Nothing below the message could work on this macOS, so it is not shown. A hidden session left over
    /// from a newer system still gets the full page, with its way back.
    static func showsOnlyRequirement(available: Bool, enabled: Bool, state: MenuBarSessionController.State) -> Bool {
        !available && !enabled && state == .visible
    }
    @ViewBuilder var body: some View {
        if Self.showsOnlyRequirement(available: model.available, enabled: model.enabled, state: model.state) {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                Label(tr("Manage menu bar"), systemImage: "menubar.rectangle").font(Theme.pageTitle)
                    .accessibilityAddTraits(.isHeader)
                Label(tr("Menu bar management currently requires macOS 27 and its native visibility interface."), systemImage: "info.circle")
                    .font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                if MenuBarSpacing.supported() { MenuBarSpacingCard() }
            }
            .padding(Theme.Space.xl).frame(minWidth: 720, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.canvas).foregroundStyle(Theme.textPrimary)
        } else { manager }
    }
    private var manager: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let apps = model.apps.filter { term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) || $0.id.localizedCaseInsensitiveContains(term) }
        let groups = Dictionary(grouping: apps, by: { model.sections[$0.id] })
        let pickable = Set(apps.filter { model.isAssignable($0.id) }.map(\.id))
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Label(tr("Manage menu bar"), systemImage: "menubar.rectangle").font(Theme.pageTitle)
                        .accessibilityAddTraits(.isHeader)
                    Text(status).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Button(action: model.restoreAll) {
                    Label(tr("Restore all icons"), systemImage: "arrow.uturn.backward")
                }
                    .buttonStyle(PillButtonStyle())
                    .accessibilityIdentifier("menubar.restoreAll")
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: Theme.Space.xs) {
                    Toggle(tr("Enable menu bar management (experimental)"), isOn: Binding(get: { model.enabled }, set: model.setEnabled))
                        .disabled(!model.canEdit).accessibilityIdentifier("menubar.enabled")
                    InfoButton(text: tr("On macOS 27 this uses a private system interface. Some system icons, including Focus, may disappear while items are hidden. Restore all icons ends the session.")
                               + "\n\n" + tr("All menu bar icons from one app move together; use ⌘-drag in the menu bar to change their physical order.")
                               + "\n\n" + tr("Clock, Control Center and other Apple system items are managed by macOS. App icons shown here are not live menu bar previews."))
                }
                Text(tr("Some apps may stay hidden even when assigned to Visible. Restore all icons if an app is missing."))
                    .font(Theme.secondary).foregroundStyle(Theme.caution).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.m).background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
            if !model.available {
                Label(tr("Menu bar management currently requires macOS 27 and its native visibility interface."), systemImage: "info.circle")
                    .font(Theme.secondary).foregroundStyle(Theme.caution)
            }
            if !model.trusted {
                HStack {
                    Text(tr("Accessibility access is required to discover menu bar apps.")).font(Theme.secondary)
                    Spacer()
                    Button(tr("Open Accessibility settings")) {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }.buttonStyle(PillButtonStyle())
                }
            }
            if let error = model.error {
                Text(error).font(Theme.secondary).foregroundStyle(Theme.caution).textSelection(.enabled)
                    .accessibilityIdentifier("menubar.error")
            }
            if !model.settingsReadable {
                Button(tr("Reset section settings and keep a backup")) { model.resetUnreadableSettings() }
            }
            DisclosureGroup(isExpanded: $showingOptions) {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    Picker(tr("Auto-collapse hidden group"), selection: Binding(get: { model.autoCollapseDelay }, set: model.setAutoCollapseDelay)) {
                        ForEach(MenuBarAutoCollapseDelay.allCases, id: \.self) { delay in
                            Text(delay == .disabled ? tr("Off") : tr("After %@ seconds", String(delay.rawValue))).tag(delay)
                        }
                    }.fixedSize().disabled(!model.canEdit)
                        .accessibilityIdentifier("menubar.autoCollapse")
                    Text(tr("Auto-collapse pauses while managing groups. Restoring all icons cancels it."))
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    MenuBarShortcutControls(shortcuts: model.shortcuts, available: model.canEdit, acceptsWork: { [weak model] in model?.featureOn == true })
                }.padding(.vertical, Theme.Space.s).padding(.leading, Theme.Space.s)
            } label: {
                Label(tr("Options…"), systemImage: "slider.horizontal.3")
                    .font(Theme.rowTitle)
            }
            .accessibilityIdentifier("menubar.options")
            .onReceive(model.shortcuts.$issue.removeDuplicates()) { issue in
                if issue != nil { showingOptions = true }
            }

            Divider()
            HStack(spacing: Theme.Space.s) {
                SearchField(text: $query, prompt: tr("Search menu bar apps"))
                    .frame(maxWidth: 300)
                Button(action: model.refresh) {
                    Image(systemName: "arrow.clockwise").frame(width: 24, height: 24)
                }.buttonStyle(.borderless)
                    .accessibilityLabel(tr("Refresh")).help(tr("Refresh")).disabled(model.loading)
                if model.loading { ProgressView().controlSize(.small) }
                if !pickable.isEmpty {
                    SelectAllButton(title: tr("Select visible"), available: pickable.count,
                                    selected: selected.intersection(pickable).count,
                                    selectAll: { selected.formUnion(pickable) }, clear: { selected.subtract(pickable) })
                        .disabled(!model.canEdit)
                }
                Spacer()
                // One switch: hide what is assigned, or show the hidden group again.
                if model.reveal == .collapsed {
                    Button { model.setReveal(.hidden) } label: { Label(tr("Show hidden group"), systemImage: "eye") }
                        .buttonStyle(PillButtonStyle()).disabled(!model.enabled).accessibilityIdentifier("menubar.showHidden")
                } else {
                    Button { model.setReveal(.collapsed) } label: { Label(tr("Hide now"), systemImage: "eye.slash") }
                        .buttonStyle(PillButtonStyle()).disabled(!model.enabled || !model.hasHiddenAssignments)
                        .help(tr("Hides the apps in Hidden and Always hidden"))
                        .accessibilityIdentifier("menubar.collapse")
                }
            }
            if model.apps.isEmpty && !model.loading {
                InspectorPanel {
                    EmptyState(symbol: "menubar.rectangle", title: tr(model.trusted ? "No menu bar apps found. Refresh after opening one." : "Your menu bar apps appear here once Accessibility access is allowed."))
                }
                Spacer(minLength: 0)
            } else { HStack(alignment: .top, spacing: 12) {
                ForEach(MenuBarSection.allCases, id: \.self) { section in
                    MenuBarDropColumn(model: model, section: section,
                                      apps: groups[section] ?? [], searching: !term.isEmpty, selected: $selected)
                }
            } }
            if !selected.isEmpty {
                HStack(spacing: Theme.Space.m) {
                    let outside = selected.subtracting(pickable).count
                    Text(outside > 0 ? tr("%1$@ selected · %2$@ outside this view", String(selected.count), String(outside)) : tr("%1$@ selected", String(selected.count)))
                        .font(Theme.secondary.monospacedDigit())
                    Button(tr("Clear selection")) { selected.removeAll() }
                        .buttonStyle(.borderless)
                    Spacer()
                    Button(tr("Review move…")) { reviewing = model.movePlan(for: selected) }
                        .buttonStyle(PillButtonStyle(prominent: true)).disabled(!model.canEdit)
                        .accessibilityIdentifier("menubar.reviewMove")
                }
            }
            if let moveNotice {
                NoticeBanner(text: moveNotice, dismiss: { self.moveNotice = nil })
            }
        }
        .padding(Theme.Space.xl).frame(minWidth: 720, minHeight: 540)
        .background(Theme.canvas).foregroundStyle(Theme.textPrimary)
        .onChange(of: model.apps.map(\.id)) { selected.formIntersection($0) }
        .sheet(item: $reviewing) { plan in
            MenuBarMoveReview(plan: plan, cancel: { reviewing = nil }) { included, target in
                let changed = model.move(plan, included: included, to: target)
                let requested = Set(plan.entries.filter { included.contains($0.id) && $0.source != target }.map(\.id))
                let skipped = requested.subtracting(changed)
                selected.subtract(Set(plan.entries.map(\.id)).subtracting(skipped))
                moveNotice = tr("Updated %1$@ group assignments · %2$@ skipped", String(changed.count), String(skipped.count))
                reviewing = nil
            }
        }
    }
    private var status: String {
        switch model.state {
        case .visible: return tr("All icons are shown")
        case .applying: return tr("Applying visibility…")
        case .applied:
            let hidden = model.apps.filter { app in
                guard model.isRunning(app.id) else { return false }
                return model.sections[app.id] == .alwaysHidden || (model.sections[app.id] == .hidden && model.reveal == .collapsed)
            }.count
            return tr("Hiding icons of %1$@ apps", String(hidden))
        case .failed: return tr("Visibility needs recovery")
        }
    }
}

private struct MenuBarShortcutControls: View {
    @ObservedObject var shortcuts: MenuBarShortcuts
    let available: Bool
    let acceptsWork:@MainActor ()->Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Toggle(tr("Global menu bar shortcuts"), isOn: Binding(get: { shortcuts.requested }, set:{if acceptsWork(){shortcuts.setRequested($0)}}))
                    .disabled(!available || shortcuts.uncertain)
                    .accessibilityIdentifier("menubar.globalShortcuts")
                Spacer()
                Text(tr("Show/hide: %1$@ · Restore all: %2$@", MenuBarShortcuts.toggleBinding.label, MenuBarShortcuts.restoreBinding.label))
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            if let issue = shortcuts.issue {
                HStack {
                    Text(issue).font(Theme.caption).foregroundStyle(Theme.caution)
                    if !shortcuts.uncertain { Button(tr("Retry shortcuts")) { if acceptsWork(){shortcuts.retry()} }.controlSize(.small) }
                }
            } else if shortcuts.requested && !shortcuts.active {
                Text(tr("Enable menu bar management to activate these shortcuts."))
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

private let menuBarAppDragType = UTType(exportedAs: MenuBarDragPayload.typeIdentifier, conformingTo: .data)

private struct MenuBarDropColumn: View {
    @ObservedObject var model: MenuBarManager
    let section: MenuBarSection
    let apps: [ManagedMenuBarApp]
    let searching: Bool
    @Binding var selected: Set<String>
    @State private var targeted = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(section.label).font(Theme.heading)
                Text(String(apps.count)).font(Theme.caption).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Theme.surfaceRaised, in: Capsule())
                Spacer()
            }
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(apps) { app in MenuBarDragCard(model: model, app: app, selected: $selected) }
                    if apps.isEmpty {
                        Label(searching ? tr("No matching items") : tr("Drop apps here"),
                              systemImage: searching ? "magnifyingglass" : "arrow.down.to.line")
                            .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, minHeight: 80)
                            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall)
                                .strokeBorder(Theme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(targeted ? Theme.accent.opacity(0.14) : Theme.surface,
                    in: RoundedRectangle(cornerRadius: Theme.radius))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(targeted ? Theme.accent : Theme.border, lineWidth: targeted ? 2 : 1))
        .contentShape(Rectangle())
        .accessibilityIdentifier("menubar.group." + section.rawValue)
        .onDrop(of: [menuBarAppDragType], delegate: MenuBarSectionDrop(model: model, section: section, targeted: $targeted))
    }
}

private struct MenuBarDragCard: View {
    @ObservedObject var model: MenuBarManager
    let app: ManagedMenuBarApp
    @Binding var selected: Set<String>
    var body: some View {
        HStack(spacing: 6) {
            if model.isAssignable(app.id) {
                SelectToggle(selected: selected.contains(app.id), locked: !model.canEdit, label: app.name) {
                    if selected.contains(app.id) { selected.remove(app.id) } else { selected.insert(app.id) }
                }.accessibilityIdentifier("menubar.select." + app.id)
            }
            if model.canEdit && model.isAssignable(app.id) {
                content.onDrag {
                    let provider = NSItemProvider()
                    if let data = model.dragData(for: app.id) {
                        provider.registerDataRepresentation(forTypeIdentifier: MenuBarDragPayload.typeIdentifier, visibility: .ownProcess) { done in
                            done(data, nil); return nil
                        }
                    }
                    provider.suggestedName = app.name
                    return provider
                }
            } else { content }
            if model.isAssignable(app.id) {
                Menu {
                    ForEach(MenuBarSection.allCases, id: \.self) { section in
                        Button(section.label) { model.assign(app.id, to: section) }
                    }
                } label: { Image(systemName: "ellipsis").frame(width: 14, height: 20) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 20).disabled(!model.canEdit)
                    .help(tr("Move %1$@ to a group", app.name))
                    .accessibilityLabel(tr("Move %1$@ to a group", app.name))
            }
        }
        .padding(8).background(selected.contains(app.id) ? Theme.accent.opacity(0.12) : Theme.surfaceRaised,
                                in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
        .accessibilityIdentifier("menubar.app." + app.id)
    }
    private var content: some View {
        HStack(spacing: 10) {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.id) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 24, height: 24)
            } else { Image(systemName: "app.dashed").frame(width: 24, height: 24) }
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(Theme.rowTitle).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if !model.isAssignable(app.id) || !model.isRunning(app.id) {
                    Text(tr(model.isAssignable(app.id) ? "Not running" : "Managed by macOS"))
                        .font(Theme.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: model.isAssignable(app.id) ? "line.3.horizontal" : "lock")
                .font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
        }
        .frame(maxWidth: .infinity).contentShape(Rectangle())
        .help((model.isAssignable(app.id) ? tr("Drag %1$@ to another group", app.name) : tr("Managed by macOS")) + "\n" + app.id)
    }
}

private struct MenuBarSectionDrop: DropDelegate {
    let model: MenuBarManager
    let section: MenuBarSection
    @Binding var targeted: Bool
    func validateDrop(info: DropInfo) -> Bool { model.canEdit && info.hasItemsConforming(to: [menuBarAppDragType]) }
    func dropEntered(info: DropInfo) { targeted = validateDrop(info: info) }
    func dropExited(info: DropInfo) { targeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        guard model.canEdit, let provider = info.itemProviders(for: [menuBarAppDragType]).first else { return false }
        provider.loadDataRepresentation(forTypeIdentifier: MenuBarDragPayload.typeIdentifier) { data, _ in
            guard let data else { return }
            Task { @MainActor in model.acceptDrop(data, into: section) }
        }
        return true
    }
}

extension MenuBarSection {
    var label: String {
        switch self {
        case .visible: return tr("Visible")
        case .hidden: return tr("Hidden")
        case .alwaysHidden: return tr("Always hidden")
        }
    }
}
