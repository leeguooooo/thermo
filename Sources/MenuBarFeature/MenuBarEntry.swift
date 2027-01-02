import AppKit
import MenuBarCore
import SwiftUI
import ThermoL10n
import ThermoUI

struct MenuBarEntry: View {
    let model: MenuBarManager?
    let close: @MainActor () -> Void
    let manage: @MainActor () -> Void
    @Environment(\.featureRowCompact) private var compact

    @ViewBuilder var body: some View {
        if compact {
            if let model, model.available {
                MenuBarShelf(model: model, close: close, manage: manage)
            }
        } else {
            HStack(spacing: Theme.Space.m) {
                Image(systemName: "menubar.rectangle").frame(width: 22).foregroundStyle(Theme.textSecondary)
                Text(tr("Manage menu bar")).font(Theme.body)
                Spacer()
                Button(tr("Open"), action: manage).buttonStyle(PillButtonStyle()).controlSize(.small)
            }.padding(.horizontal, Theme.Space.m).padding(.vertical, 8)
        }
    }
}

extension MenuBarManager {
    func shelfApps(matching text: String) -> [ManagedMenuBarApp] {
        guard featureOn, enabled, trusted else { return [] }
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = apps.filter {
            isAssignable($0.id) && isRunning($0.id) &&
            (term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) || $0.id.localizedCaseInsensitiveContains(term))
        }
        return filtered.filter { sections[$0.id] != .visible } + filtered.filter { sections[$0.id] == .visible }
    }
}

private struct MenuBarShelf: View {
    @ObservedObject var model: MenuBarManager
    let close: @MainActor () -> Void
    let manage: @MainActor () -> Void
    @State private var query = ""
    @State private var searching = false
    @State private var failure: String?
    @State private var opening: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(action: manage) {
                    Label(tr("Manage menu bar"), systemImage: "menubar.rectangle").font(Theme.rowTitle)
                }
                Spacer(minLength: 0)
                if model.enabled {
                    if model.loading { ProgressView().controlSize(.small) }
                    Button {
                        searching.toggle()
                        query = ""
                    } label: { Image(systemName: searching ? "xmark.circle" : "magnifyingglass") }
                    .accessibilityLabel(searching ? tr("Dismiss") : tr("Search menu bar apps"))
                    if model.hasHiddenAssignments {
                        Button(model.reveal == .collapsed ? tr("Show hidden group") : tr("Collapse groups")) {
                            model.setReveal(model.reveal == .collapsed ? .hidden : .collapsed)
                        }.font(Theme.caption).foregroundStyle(Theme.accent)
                    }
                } else {
                    Button(action: manage) { Image(systemName: "chevron.right") }.accessibilityLabel(tr("Open"))
                }
            }.buttonStyle(.plain)
            if model.enabled {
                if searching {
                    TextField(tr("Search menu bar apps"), text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            let matches = model.shelfApps(matching: query)
                            if matches.count == 1, let app = matches.first { open(app) }
                        }
                }
                let matches = model.shelfApps(matching: query)
                if matches.isEmpty && !model.loading {
                    Text(model.trusted ? tr("No matching icons") : tr("Accessibility access is required to discover menu bar apps."))
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 5)], spacing: 8) {
                    ForEach(matches) { app in
                        Button { open(app) } label: {
                            VStack(spacing: 3) {
                                Image(nsImage: NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first?.icon ?? NSImage(named: NSImage.applicationIconName) ?? NSImage())
                                    .resizable().frame(width: 30, height: 30)
                                    .overlay(alignment: .bottomTrailing) {
                                        if model.sections[app.id] != .visible {
                                            Image(systemName: model.sections[app.id] == .hidden ? "eye.slash.fill" : "lock.fill")
                                                .font(.system(size: 9)).padding(2).background(Theme.canvas, in: Circle())
                                        }
                                    }
                                Text(app.name).font(Theme.caption).lineLimit(1).truncationMode(.tail)
                            }.frame(maxWidth: .infinity).padding(.vertical, 4)
                                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain).disabled(opening != nil).help(app.name)
                        .contextMenu {
                            Button(tr("Open app")) {
                                if let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.id).first {
                                    close()
                                    running.activate(options: [])
                                }
                            }
                            Divider()
                            ForEach(MenuBarSection.allCases, id: \.self) { section in
                                Button(section.label) {
                                    model.assign(app.id, to: section)
                                }.disabled(model.sections[app.id] == section || !model.canEdit)
                            }
                        }
                    }
                }
            }
            if let message = model.error ?? failure {
                Text(message).font(Theme.caption).foregroundStyle(Theme.caution)
            }
            if model.state != .visible {
                Button(tr("Restore all icons"), action: model.restoreAll).controlSize(.small)
            }
        }
        .padding(10).foregroundStyle(Theme.textPrimary)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.radius))
        .samplingWhileVisible { _, visible in
            if visible && model.enabled { model.refresh() }
            if !visible { query = ""; searching = false; failure = nil }
        }
    }

    private func open(_ app: ManagedMenuBarApp) {
        guard opening == nil, model.shelfApps(matching: "").contains(app) else { return }
        opening = app.id
        failure = nil
        Task {
            defer { opening = nil }
            let result = await Task.detached(priority: .userInitiated) {
                MenuBarExtra.open(bundle: app.id)
            }.value
            guard model.featureOn else { return }
            if result { close() }
            else { failure = tr("Could not open the menu. Right-click the icon to open the app or change its group.") }
        }
    }
}

// Resolve the owning process and its extra again on each click. Never synthesize a screen click
// or choose arbitrarily between multiple extras belonging to one app.
enum MenuBarExtra {
    static func open(bundle: String) -> Bool {
        guard MenuBarSections.isAssignable(bundle), AXIsProcessTrusted() else { return false }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        guard apps.count == 1, let app = apps.first, !app.isTerminated else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, "AXExtrasMenuBar" as CFString, &value) == .success,
              let bar = value, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        let extras = bar as! AXUIElement
        AXUIElementSetMessagingTimeout(extras, 0.25)
        guard AXUIElementCopyAttributeValue(extras, kAXChildrenAttribute as CFString, &value) == .success,
              let items = value as? [AXUIElement], items.count == 1, let item = items.first else { return false }
        var pid: pid_t = 0
        guard AXUIElementGetPid(item, &pid) == .success, pid == app.processIdentifier, !app.isTerminated else { return false }
        AXUIElementSetMessagingTimeout(item, 0.5)
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }
}
