import ThermoUI
import NativeFeatureAPI
import AppKit
import CleanKit
import SwiftUI
import ThermoL10n

@MainActor final class BrowserArchiveState {
    var requested=false
    static let notification=Notification.Name("dev.thermo.archiveBackgroundTabs")
}

struct TabWorkspaceActions: Sendable {
    var inventory:@Sendable (String) async throws->TabWorkspace.Inventory = {try await TabWorkspace.inventory(app:$0)}
    var archives:@Sendable () throws->[TabWorkspace.Archive] = {try TabWorkspace.archives()}
    var assign:@Sendable ([TabWorkspace.Page],String?) throws->Void = {try TabWorkspace.assign($0,name:$1)}
    var archive:@Sendable ([TabWorkspace.Page],String,String) async throws->TabWorkspace.Archive = {try await TabWorkspace.archive($0,app:$1,name:$2)}
    var remove:@Sendable (UUID) throws->Void = {_ = try TabWorkspace.removeArchive($0)}
    var restore:@Sendable (UUID,Int?) async throws->TabWorkspace.Archive = {try await TabWorkspace.restore($0,destinationWindow:$1)}
}
@MainActor
final class TabWorkspaceModel: ObservableObject {
    let work=FeatureTasks()
    private let actions:TabWorkspaceActions
    @Published private(set) var mutating=false
    private var generation=UUID()
    private var pendingRefresh=false
    let app: String
    @Published var inventory: TabWorkspace.Inventory?
    @Published var saved: [TabWorkspace.Archive] = []
    @Published var selected: Set<String> = []
    @Published var busy = false
    @Published var error: String?
    /// The last failure was the Automation permission, which only System Settings can change.
    @Published private(set) var needsAutomation = false
    @Published var notice: String?
    @Published var allWindows = false
    @Published var window: Int?
    private(set) var didLoad=false
    struct Preview: Codable { var inventory: TabWorkspace.Inventory; var saved: [TabWorkspace.Archive] }
    private(set) var isPreview = false
    init(enabled:@escaping ()->Bool = {true}, app: String, preview: Preview? = nil, actions:TabWorkspaceActions = .init()) {
        self.app = app;self.actions=actions;work.enabled=enabled
        guard enabled() else{return}
        if let preview {
            inventory = preview.inventory; saved = preview.saved; isPreview = true; didLoad=true; return
        }
        let args = CommandLine.arguments
        if args.contains("--offscreen"), let i = args.firstIndex(of: "--tabs-fixture"), i + 1 < args.count {
            do {
                let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
                let data = try decoder.decode(Preview.self, from: Data(contentsOf: URL(fileURLWithPath: args[i + 1])))
                inventory = data.inventory; saved = data.saved; isPreview = true
                didLoad=true
            } catch { self.error = error.localizedDescription; isPreview = true; didLoad=true }
        }
    }
    var pages: [TabWorkspace.Page] {
        (inventory?.pages ?? []).filter { allWindows || $0.tab.window == (window ?? inventory?.pages.first?.tab.window) }
    }
    func windowNumber(_ id: Int) -> Int? {
        var seen = Set<Int>()
        for page in inventory?.pages ?? [] where seen.insert(page.tab.window).inserted {
            if page.tab.window == id { return seen.count }
        }
        return nil
    }
    func windowLabel(_ id: Int) -> String {
        let label = tr("Window %1$@", String(windowNumber(id) ?? 1))
        let active = inventory?.pages.first { $0.tab.window == id && $0.tab.active == true }
        return label + (active.map { " · " + String(($0.tab.title.isEmpty ? TabWorkspace.site($0.tab.url) : $0.tab.title).prefix(28)) } ?? "")
    }
    var chosen: [TabWorkspace.Page] { pages.filter { selected.contains($0.id) } }
    var candidates: [TabWorkspace.Page] { pages.filter(\.canArchive) }
    func selectWindow(_ id: Int) { window = id; selected = [] }
    func selectAllWindows(_ value: Bool) { allWindows = value; selected = [] }
    /// `keepError`: after an action, its failure must stay on screen while the list reloads.
    func refresh(keepError: Bool = false) {
        guard work.acceptsWork else{return}
        guard !isPreview else{return}
        if busy {
            if !mutating && !work.hasOperations {pendingRefresh=true}
            return
        }
        busy = true
        if !keepError { error = nil }
        let app = app,token=generation
        work.runOnMain { [self] in
            guard self.work.acceptsWork,self.generation==token else{self.finishRefresh();return}
            let actions=self.actions
            do {
                let inv = try await Task.detached { try await actions.inventory(app) }.value
                try Task.checkCancellation()
                guard self.work.acceptsWork else{self.finishRefresh();return}
                let records = try await Task.detached { try actions.archives() }.value
                guard self.work.acceptsWork,self.generation==token else{self.finishRefresh();return}
                didLoad=true; needsAutomation = false
                inventory = inv
                if let window, !inv.pages.contains(where: { $0.tab.window == window }) {
                    self.window = nil
                    if !allWindows { selected.removeAll() }
                }
                saved = records.filter { $0.app == app }
                selected.formIntersection(Set(inv.pages.map(\.id)))
            } catch {
                guard self.work.acceptsWork,self.generation==token else{self.finishRefresh();return}
                needsAutomation = (error as? TabWorkspace.WorkspaceError) == TabWorkspace.unreadable
                // A failed reload keeps the old list on screen; say so, since it may be out of date.
                self.error = tr(error.localizedDescription) + (inventory != nil ? "\n" + tr("This is the previous list. Refresh before taking action.") : "")
                didLoad=true
            }
            finishRefresh()
        }
    }
    private func finishRefresh() {
        busy=false
        let pending=pendingRefresh;pendingRefresh=false
        if pending && work.acceptsWork {refresh()}
    }
    func group(_ name: String?) {
        guard work.acceptsWork else{return}
        let selection = name == nil ? pages : chosen
        guard !selection.isEmpty, !busy, !isPreview else { return }; busy = true; mutating=true; error = nil
        work.runOnMain { [self] in
            let actions=self.actions
            do { try await Task.detached { try actions.assign(selection,name) }.value }
            catch { self.error = tr(error.localizedDescription) }
            busy = false; mutating=false; refresh(keepError: true)
        }
    }
    func archive(_ selection: [TabWorkspace.Page], name: String) {
        guard work.acceptsWork else{return}
        guard !busy, !isPreview else { return }; busy = true; mutating=true; error = nil; let app = app
        work.runOnMain { [self] in
            let actions=self.actions
            do {
                let record = try await Task.detached { try await actions.archive(selection,app,name) }.value
                notice = tr("Saved %1$@ pages; closed %2$@. Skipped or unconfirmed pages remain listed in the saved batch.", String(record.entries.count), String(record.closed))
                selected.subtract(record.entries.filter { $0.status == "closed" }.map { $0.page.id })
            } catch { self.error = tr(error.localizedDescription) }
            busy = false; mutating=false; refresh(keepError: true)
        }
    }
    func forget(_ record: TabWorkspace.Archive) {
        guard work.acceptsWork else{return}
        guard !busy, !isPreview else { return }; busy = true; mutating=true; error = nil
        work.runOnMain { [self] in
            let actions=self.actions
            do {
                try await Task.detached { try actions.remove(record.id) }.value
                notice = tr("Moved the saved batch to the Trash.")
            } catch { self.error = tr(error.localizedDescription) }
            busy = false; mutating=false; refresh(keepError: true)
        }
    }
    func restore(_ record: TabWorkspace.Archive, destinationWindow: Int? = nil) {
        guard work.acceptsWork else{return}
        guard !busy, !isPreview else { return }; busy = true; mutating=true; error = nil
        work.runOnMain { [self] in
            let actions=self.actions
            do {
                let result = try await Task.detached { try await actions.restore(record.id,destinationWindow) }.value
                let restored = result.entries.filter { $0.restoreState == "restored" }.count
                notice = tr("%1$@ pages reopened. Unconfirmed operations are not retried automatically.", String(restored))
            } catch { self.error = Self.restoreFailure(error.localizedDescription, chosenWindow: destinationWindow != nil) }
            busy = false; mutating=false; refresh(keepError: true)
        }
    }
    func retireRead() {if !mutating && !work.hasOperations {generation=UUID();pendingRefresh=false}}
    func stopFeature() {work.stop();generation=UUID();pendingRefresh=false}
    func finishFeatureStop() async {
        await work.finish()
        inventory=nil;saved=[];selected=[];busy=false;error=nil;notice=nil
        didLoad=false
    }

}

extension TabWorkspaceModel {
    /// True when none of the batch's pages still have their original window open (only known once tabs are loaded).
    func originalWindowGone(_ record: TabWorkspace.Archive) -> Bool {
        guard let pages = inventory?.pages else { return false }
        let open = Set(pages.map(\.tab.window))
        let pending = record.entries.filter { $0.status == "closed" && $0.restoreState == nil }
        return !pending.isEmpty && pending.allSatisfy { !open.contains($0.page.tab.window) }
    }
    /// The core speaks in CLI terms (--window). In the app, point at the window menu instead.
    static func restoreFailure(_ message: String, chosenWindow: Bool) -> String {
        let windowGone = message.hasPrefix("Destination window is unavailable") || message.hasPrefix("The original browser session ended")
        guard windowGone, !chosenWindow else { return tr(message) }
        return tr("The window these tabs came from is closed. Open “Links, results and reopening options” and choose a window under “Reopen in a specific window”.")
    }
}

enum TabWorkspaceTask: String, CaseIterable, Identifiable {
    case organize, archive, saved
    var id: String { rawValue }
    var title: String {
        switch self {
        case .organize: return tr("Organize in Chrome")
        case .archive: return tr("Save and close for later")
        case .saved: return tr("Saved for later")
        }
    }
}

struct TabWorkspaceView: View {
    @StateObject private var model: TabWorkspaceModel
    @State private var search = ""
    @State private var groupName = ""
    @State private var onlySelected = false
    @State private var plan: Plan?
    @State private var categorizing = false
    @State private var collapsed: Set<String> = []
    @Binding var task: TabWorkspaceTask
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    struct Plan: Identifiable {
        let id = UUID()
        var pages: [TabWorkspace.Page] = []
        var archive: TabWorkspace.Archive?
        var destinationWindow: Int?
        var name: String = ""
        /// Remove the saved record itself instead of reopening it.
        var forget = false
    }
    let archive:BrowserArchiveState
    init(model: TabWorkspaceModel, archive:BrowserArchiveState, task: Binding<TabWorkspaceTask>) {
        self.archive=archive
        _model = StateObject(wrappedValue:model)
        _task = task
    }
    var filtered: [TabWorkspace.Page] {
        Self.filter(onlySelected ? model.chosen : model.pages, search: search)
    }
    static func filter(_ pages: [TabWorkspace.Page], search: String) -> [TabWorkspace.Page] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return pages }
        return pages.filter { ($0.tab.title + " " + $0.tab.url + " " + $0.group).localizedCaseInsensitiveContains(query) }
    }
    var eligibleSelection: [TabWorkspace.Page] { model.chosen.filter(\.canArchive) }
    /// What a tick can be put on: closable tabs, or any tab while sorting the list into categories.
    func pickable(_ pages: [TabWorkspace.Page]) -> [TabWorkspace.Page] {
        model.busy ? [] : pages.filter { $0.canArchive || categorizing }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if task != .saved { scopePicker } else { savedToolbar }
                if let error = model.error {
                    NoticeBanner(text: error, action: model.needsAutomation ? (tr("Open System Settings"), {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
                    }) : nil, dismiss: { model.error = nil })
                }
                if let notice = model.notice { NoticeBanner(text: notice, dismiss: { model.notice = nil }) }
                if task != .saved, let hint = model.inventory?.hint {
                    HStack(spacing: Theme.Space.s) {
                        Image(systemName: "exclamationmark.shield").foregroundStyle(Theme.caution)
                        Text(tr("Some browser protection details are missing")).font(Theme.secondary.weight(.medium)).foregroundStyle(Theme.textPrimary)
                        InfoButton(text: tr("Refresh after connecting the browser extension. Tabs with unknown protection stay open.") + "\n\n" + tr(hint),
                                   title: tr("Connection details"))
                        Spacer()
                    }
                    .padding(.horizontal, Theme.Space.m).padding(.vertical, Theme.Space.s)
                    .background(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous).fill(Theme.caution.opacity(0.08)))
                }
            }
            .pageColumn().padding(.bottom, Theme.Space.m)
            switch task {
            case .saved: savedGroups
            case .organize:
                ScrollView {
                    NativeTabOrganizerView(app: model.app, pages: model.pages, unread: model.inventory == nil, explained: model.error != nil, nativeGroups: model.inventory?.nativeGroups ?? [],
                                           renameProfiles: model.inventory?.renameProfiles ?? [],
                                           working: $model.busy,
                                           previewOnly: model.isPreview, scope:model.work, refresh: { model.refresh() })
                        .pageColumn().padding(.bottom, Theme.Space.xl)
                }
            case .archive: archiveTabs
            }
        }
        .onAppear { model.refresh() }
        .onChange(of: model.window) { _ in onlySelected = false }
        .onChange(of: model.allWindows) { _ in onlySelected = false }
        .onReceive(NotificationCenter.default.publisher(for: BrowserArchiveState.notification,object:archive)) { _ in model.refresh() }
        .onChange(of: model.busy) { busy in
            if !busy && archive.requested && model.app == "Google Chrome" {
                archive.requested = false
                task = .archive; model.allWindows = false; model.window = nil
                if !model.candidates.isEmpty { requestArchive(model.candidates) }
            }
        }
        .sheet(item: $plan) { value in
            if value.forget, let record = value.archive {
                ConfirmSheet(title: tr("Remove this saved batch?"),
                             summary: tr("The record and its %1$@ links move to the Trash. Open tabs are not touched.", String(record.entries.count)),
                             destructive: true, heading: tr("Links in this batch"),
                             lines: record.entries.map { $0.page.tab.title + " · " + TabWorkspace.site($0.page.tab.url) },
                             footnote: tr("Put it back from the Trash in Finder if you need it again."),
                             confirmTitle: tr("Move to Trash"),
                             confirm: { plan = nil; model.forget(record) }, cancel: { plan = nil })
            } else if let record = value.archive {
                ConfirmSheet(title: tr("Reopen saved tabs?"),
                             summary: tr("Only tabs confirmed closed and not already reopened will be opened. Other entries stay as they are."),
                             destructive: false, heading: tr("Pages affected"),
                             lines: record.entries.filter { $0.status == "closed" && $0.restoreState == nil }.map { $0.page.tab.title + " · " + TabWorkspace.site($0.page.tab.url) },
                             footnote: tr("Pages load fresh from their saved links; earlier form input and scroll position do not come back."),
                             confirmTitle: tr("Reopen tabs"), confirm: { plan = nil; model.restore(record, destinationWindow: value.destinationWindow) },
                             cancel: { plan = nil })
            } else {
                BrowserTabReview(tabs: value.pages.map(\.tab), name: value.name, title: tr("Review selected pages"),
                                 summary: tr("Links are saved on this Mac first, then only the listed tabs are closed. You can reopen them from Saved for later."),
                                 footnote: tr("Unsaved form input and page state are not saved. Current, pinned, audio, private and agent tabs stay open; pages that changed are skipped."),
                                 confirmTitle: tr("Save links and close tabs"), position: { tab in
                                     model.windowNumber(tab.window).map { tr("Window %1$@ · tab %2$@", String($0), String(tab.index)) }
                                 }, cancel: { plan = nil }) { tabs, name in
                    let included = Set(tabs.map(\.selectionID))
                    model.selected.subtract(Set(value.pages.map(\.id)).subtracting(included))
                    plan = nil
                    guard let picked = Self.archivePlan(value.pages.filter { included.contains($0.tab.selectionID) }, name: name ?? value.name) else { return }
                    model.archive(picked.pages, name: picked.name)
                }
            }
        }
    }

    var refreshButton: some View {
        Button { model.refresh() } label: {
            HStack(spacing: 6) {
                if model.busy { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.clockwise") }
                Text(model.busy ? tr("Reading tabs…") : tr("Refresh tabs"))
            }
        }
        .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(model.busy)
    }

    var savedToolbar: some View {
        HStack {
            // The empty state below already says there is nothing saved; "0 saved" would repeat it.
            if !model.saved.isEmpty {
                Text(tr("%1$@ saved", String(model.saved.count))).font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            refreshButton
        }
    }

    var scopePicker: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.m) { scopeControls; scopeCount; Spacer(); refreshButton }.frame(minWidth: 600)
            VStack(alignment: .leading, spacing: Theme.Space.s) { scopeControls; HStack { scopeCount; Spacer(); refreshButton } }
        }
    }
    var scopeControls: some View {
        HStack(spacing: Theme.Space.s) {
            Picker(selection: Binding(get: { model.allWindows }, set: { model.selectAllWindows($0) })) {
                Text(tr("One window")).tag(false)
                Text(tr("All Chrome windows")).tag(true)
            } label: {
                Label(tr("Scope"), systemImage: "macwindow")
            }
            .pickerStyle(.menu).fixedSize().controlSize(.small)
            if !model.allWindows, let inventory = model.inventory, !inventory.pages.isEmpty {
                Picker(tr("Window"), selection: Binding(get: { model.window ?? inventory.pages.first?.tab.window ?? 0 }, set: { model.selectWindow($0) })) {
                    ForEach(Array(Set(inventory.pages.map { $0.tab.window })).sorted(), id: \.self) { id in Text(model.windowLabel(id)).tag(id) }
                }.labelsHidden().controlSize(.small).frame(maxWidth: 230)
            }
        }
    }
    @ViewBuilder var scopeCount: some View {
        // Nothing read is not the same as no tabs.
        if model.inventory != nil {
            Text(tr("%1$@ tabs · %2$@ protected", String(model.pages.count), String(model.pages.filter { !$0.canArchive }.count)))
                .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                .contentTransition(.numericText())
        }
    }
    static func archivePlan(_ selection: [TabWorkspace.Page], name: String) -> Plan? {
        let pages = selection.filter(\.canArchive)
        guard !pages.isEmpty else { return nil }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Plan(pages: pages, name: name.isEmpty ? tr("Saved tabs") : name)
    }
    func requestArchive(_ pages: [TabWorkspace.Page], name: String? = nil) {
        plan = Self.archivePlan(pages, name: name ?? "")
    }
    var archiveTabs: some View {
        let visiblePages = filtered
        let groups = Dictionary(grouping: visiblePages, by: \.group)
        let all = pickable(visiblePages)
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    HStack(spacing: Theme.Space.s) {
                        Image(systemName: "archivebox").font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.accent)
                        Text(tr("Put unused tabs away for later")).font(Theme.heading).foregroundStyle(Theme.textPrimary)
                        InfoButton(text: tr("Save their links on this Mac, then close the tabs. Reopen them from Saved for later when you need them.")
                                   + "\n\n" + tr("Form input, scroll positions and sign-in state are not saved."))
                        Spacer()
                    }
                    HStack(spacing: Theme.Space.s) {
                        SearchField(text: $search, prompt: tr("Search title, website or category"))
                        ThermoTabs(selection: $onlySelected, options: [(false, tr("All pages")), (true, tr("Selected"))],
                                   size: .small, label: tr("Pages"))
                    }
                    if model.candidates.isEmpty && !model.busy && model.inventory != nil {
                        Text(tr("No tabs can be safely closed in this scope. Protected tabs are kept."))
                            .font(Theme.caption).foregroundStyle(Theme.textTertiary)
                    }
                    if model.busy && model.inventory == nil { SkeletonList(rows: 5) }
                    ForEach(groups.keys.sorted(), id: \.self) { group in
                        groupRow(group, pages: groups[group] ?? [])
                    }
                    if visiblePages.isEmpty && !(model.inventory == nil && (model.busy || model.error != nil)) {
                        InspectorPanel {
                            EmptyState(symbol: "rectangle.stack", title: model.inventory == nil ? tr("Tabs appear here once they can be read.") : search.isEmpty ? tr("No tabs in this scope. Choose another window or refresh.") : tr("No matching pages."))
                        }
                    }
                    DisclosureGroup(isExpanded: $categorizing) {
                        VStack(alignment: .leading, spacing: Theme.Space.s) {
                            Text(tr("These categories only change the list in Thermo. They do not change Chrome groups or close any tabs."))
                                .font(Theme.caption).foregroundStyle(Theme.textTertiary)
                            ViewThatFits(in: .horizontal) {
                                HStack { categoryName; categoryActions }.frame(minWidth: 620)
                                VStack(alignment: .leading, spacing: Theme.Space.s) { categoryName; categoryActions }
                            }
                        }.padding(.top, Theme.Space.s)
                    } label: {
                        Text(tr("Optional: organize this list with your own categories")).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m).glass()
                }
                .pageColumn().padding(.bottom, Theme.Space.xl)
            }
            ActionBar {
                SelectAllButton(available: all.count, selected: all.filter { model.selected.contains($0.id) }.count,
                                selectAll: { model.selected.formUnion(all.map(\.id)) },
                                clear: { model.selected.subtract(all.map(\.id)) })
                if !model.selected.isEmpty {
                    let outsideView = model.selected.subtracting(visiblePages.map(\.id)).count
                    Text(outsideView > 0 ? tr("%1$@ selected · %2$@ outside this view", String(model.chosen.count), String(outsideView))
                         : tr("%1$@ selected · %2$@ can be saved and closed", String(model.chosen.count), String(eligibleSelection.count)))
                        .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                        .contentTransition(.numericText())
                }
                Spacer()
                if !model.selected.isEmpty {
                    Button(tr("Clear selection")) { model.selected = []; onlySelected = false }.buttonStyle(.borderless)
                }
                archivePrimary
            }
        }
    }
    /// With nothing ticked, the button offers every closable tab the list currently shows — never
    /// tabs hidden by the search, which the user cannot see before reviewing.
    var archiveDefault: [TabWorkspace.Page] { onlySelected ? eligibleSelection : Self.archiveDefault(model, search: search) }
    static func archiveDefault(_ model: TabWorkspaceModel, search: String) -> [TabWorkspace.Page] {
        model.selected.isEmpty ? filter(model.pages, search: search).filter(\.canArchive) : model.chosen.filter(\.canArchive)
    }
    var archivePrimary: some View {
        let pages = archiveDefault
        return Button { requestArchive(pages) } label: {
            Label(tr("Review saving %1$@ tabs", String(pages.count)), systemImage: "archivebox")
        }.buttonStyle(PillButtonStyle(prominent: true)).disabled(model.busy || pages.isEmpty)
    }
    var categoryName: some View { TextField(tr("Category name for selected tabs"), text: $groupName).textFieldStyle(.roundedBorder) }
    var categoryActions: some View {
        HStack {
            Button(tr("Apply category")) { model.group(groupName) }.buttonStyle(PillButtonStyle()).controlSize(.small)
                .disabled(model.chosen.isEmpty || groupName.trimmingCharacters(in: .whitespaces).isEmpty || model.busy)
            Button(tr("Reset this list by website")) { model.group(nil) }.buttonStyle(PillButtonStyle()).controlSize(.small)
                .disabled(model.busy || model.pages.isEmpty)
        }
    }
    /// One website or category: a header that ticks or clears the whole group, then its tabs.
    func groupRow(_ name: String, pages: [TabWorkspace.Page]) -> some View {
        let closable = pages.filter(\.canArchive)
        let picks = pickable(pages)
        let open = !collapsed.contains(name)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Space.s) {
                SelectAllButton(title: name, available: picks.count, selected: picks.filter { model.selected.contains($0.id) }.count,
                                selectAll: { model.selected.formUnion(picks.map(\.id)) },
                                clear: { model.selected.subtract(picks.map(\.id)) })
                Text(tr("%1$@ tabs", String(pages.count))).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                Spacer()
                if closable.isEmpty {
                    Label(tr("All tabs kept"), systemImage: "lock.fill").font(Theme.caption).foregroundStyle(Theme.textTertiary)
                } else {
                    Button(tr("Save and close %1$@", String(closable.count))) { requestArchive(closable, name: name) }
                        .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(model.busy)
                }
                Button {
                    withAnimation(Theme.standard.unlessReduced(reduceMotion)) {
                        if open { collapsed.insert(name) } else { collapsed.remove(name) }
                    }
                } label: { DisclosureChevron(expanded: open) }
                .buttonStyle(.plain).accessibilityLabel(name).accessibilityValue(open ? tr("Expanded") : tr("Collapsed"))
            }
            .padding(.horizontal, Theme.Space.m).padding(.vertical, 10)
            if open {
                ForEach(pages) { page in
                    InspectorDivider(inset: 44)
                    tabRow(page)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .glass()
        .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
    }
    func tabRow(_ page: TabWorkspace.Page) -> some View {
        let on = model.selected.contains(page.id)
        let locked = !page.canArchive && !categorizing
        let title = page.tab.title.isEmpty ? page.tab.url : page.tab.title
        return HStack(alignment: .center, spacing: Theme.Space.s) {
            SelectToggle(selected: on, locked: locked, label: title) {
                if on { model.selected.remove(page.id) } else { model.selected.insert(page.id) }
            }
            .disabled(model.busy)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.body).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Text(TabWorkspace.site(page.tab.url)).font(Theme.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
            Spacer()
            if model.allWindows { Text(model.windowLabel(page.tab.window)).font(Theme.caption).foregroundStyle(Theme.textTertiary).lineLimit(1) }
            if let reason = page.protectedReason { StatusTag(text: tr(reason)) }
        }
        .padding(.horizontal, Theme.Space.m).padding(.vertical, 6)
        .background(on ? Theme.accent.opacity(0.07) : .clear)
        .hoverHighlight()
    }
    var openWindows: [Int] { Array(Set((model.inventory?.pages ?? []).map { $0.tab.window })).sorted() }
    var savedGroups: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.m) {
                if model.saved.isEmpty {
                    InspectorPanel {
                        VStack(spacing: Theme.Space.m) {
                            EmptyState(symbol: "archivebox", title: tr("Nothing saved for later yet"),
                                       detail: tr("Use Save and close to keep links here before putting unused tabs away."))
                                .padding(.bottom, -Theme.Space.xl)
                            Button(tr("Choose tabs to save")) { task = .archive }.buttonStyle(PillButtonStyle(prominent: true))
                                .padding(.bottom, Theme.Space.xl)
                        }
                    }
                }
                ForEach(model.saved) { record in
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(record.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                Text(record.saved, style: .date).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                            }
                            Spacer()
                            Text(tr("%1$@ saved · %2$@ closed · %3$@ not yet reopened", String(record.entries.count), String(record.closed), String(record.remaining)))
                                .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                            // Nothing left to reopen: the line below says so; a greyed "Reopen 0 tabs" adds nothing.
                            if record.remaining == 0 {
                                Button(tr("Remove record…")) { plan = Plan(archive: record, forget: true) }
                                    .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(model.busy)
                            }
                            if record.remaining > 0 {
                                if model.originalWindowGone(record), !openWindows.isEmpty {
                                    // The original window is closed, so the default reopen would fail: ask for a window instead.
                                    Menu(tr("Reopen %1$@ tabs in…", String(record.remaining))) {
                                        ForEach(openWindows, id: \.self) { window in
                                            Button(model.windowLabel(window)) { plan = Plan(archive: record, destinationWindow: window) }
                                        }
                                    }
                                    .controlSize(.small).fixedSize().disabled(model.busy)
                                    .help(tr("The window these tabs came from is closed."))
                                } else {
                                    Button(tr("Reopen %1$@ tabs", String(record.remaining))) { plan = Plan(archive: record) }
                                        .buttonStyle(PillButtonStyle(prominent: true)).controlSize(.small)
                                        .disabled(model.busy)
                                }
                            }
                        }
                        if record.remaining == 0 {
                            Text(tr("No confirmed closed tabs remain to reopen.")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                        }
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: Theme.Space.m) {
                                Menu(tr("Reopen in a specific window")) {
                                    ForEach(openWindows, id: \.self) { window in
                                        Button(model.windowLabel(window)) { plan = Plan(archive: record, destinationWindow: window) }
                                    }
                                }.controlSize(.small).fixedSize().disabled(record.remaining == 0 || model.busy)
                                Spacer()
                                // Reopening is the main path; removing sits at the far end of the same row.
                                if record.remaining > 0 {
                                    Button(tr("Remove record…")) { plan = Plan(archive: record, forget: true) }
                                        .buttonStyle(.plain).font(Theme.caption).foregroundStyle(Theme.textSecondary).disabled(model.busy)
                                }
                                }.padding(.vertical, Theme.Space.s)
                                ForEach(record.entries) { entry in
                                    InspectorDivider(inset: 0)
                                    HStack(alignment: .top) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.page.tab.title).font(Theme.secondary).foregroundStyle(Theme.textPrimary)
                                            Link(entry.page.tab.url, destination: URL(string: entry.page.tab.url) ?? URL(string: "about:blank")!)
                                                .font(Theme.caption).lineLimit(1)
                                        }
                                        Spacer()
                                        Text(tr(entry.restoreState ?? entry.status)).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                                    }.padding(.vertical, 6)
                                }
                            }
                        } label: {
                            Text(tr("Links, results and reopening options")).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .padding(Theme.Space.l).glass()
                }
            }
            .pageColumn().padding(.bottom, Theme.Space.xl)
        }
    }
}
