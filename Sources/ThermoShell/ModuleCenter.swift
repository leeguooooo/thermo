import ModuleKernelCore
import NativeFeatureAPI
import ToolsControlAPI
import ThermoUI
import AppKit
import ExtensionKit
import ModuleHost
import ModuleDevKit
import ModuleKit
import SwiftUI
import ThermoL10n

/// The app's one module manager and what the UI is built from: the pages of the modules that are on.
/// Which modules are on is remembered per module; builtin defaults also follow the installation cohort.
@MainActor final class ModuleCenter: ObservableObject {
    static let shared = ModuleCenter(startBuiltin: NativeModules.start, updatesAppMenu: true, commandHome:NSHomeDirectory(), declarative: .shared)

    struct Page: Identifiable, Equatable {
        var module: ModuleManifest
        var entry: ModuleManifest.Entry
        var id: String { module.id + ":" + entry.id }
        var target: MainPage { .module(module.id, entry.id) }
        var depth: Int { module.depth(of: entry.id) }
    }

    let manager: ModuleManager
    private let defaults: UserDefaults
    private let updatesAppMenu: Bool
    private let commandHome:String?
    private let prepareBuiltinStop: @MainActor (String) throws -> NativeModules.FinishStop?
    private let startBuiltin: @MainActor (String) -> Void
    @Published private(set) var changing = Set<String>()
    @Published private(set) var switchIssues: [String: String] = [:]
    enum StopProgress:Equatable {case waiting,nativeFinished,processExited,refused(String)}
    @Published private(set) var stopProgress:[String:StopProgress]=[:]
    @Published private(set) var statuses: [ModuleManager.Status] = []
    var visibleStatuses: [ModuleManager.Status] { statuses.filter { NativeModules.workerOwner($0.manifest.id) == nil } }
    /// Bumped when a built-in feature is switched, so views that show its entries update.
    @Published private(set) var revision = 0
    /// False until the modules inside the app have been read.
    @Published private(set) var loaded = false
    private var started = false

    init(manager: ModuleManager? = nil, defaults: UserDefaults = .standard,
         prepareBuiltinStop: @escaping @MainActor (String) throws -> NativeModules.FinishStop? = {try NativeModules.prepareStop($0)},
         startBuiltin: @escaping @MainActor (String) -> Void = { _ in },
         updatesAppMenu: Bool = false, commandHome:String? = nil, declarative: DeclarativeModules? = nil) {
        self.manager = manager ?? ModuleManager(); self.defaults = defaults
        self.declarative = declarative ?? DeclarativeModules()
        self.prepareBuiltinStop = prepareBuiltinStop
        self.startBuiltin = startBuiltin
        self.updatesAppMenu = updatesAppMenu;self.commandHome=commandHome
    }

    static func key(_ id: String) -> String { ModulePreferences.key(id) }

    /// The person's choice for a module, or its installation policy when they never chose.
    /// `bool(forKey:)` also reads a value given on the command line (`-module.enabled.<id> NO`).
    static func stored(_ manifest: ModuleManifest, in defaults: UserDefaults) -> Bool {
        ModulePreferences.isEnabled(manifest, in: defaults)
    }

    /// Reads the modules and starts the ones that are on and meant to run in the background.
    func start(prewarmBuiltins: Bool = true) {
        guard !started else { return }
        started = true
        if prewarmBuiltins {
            for manifest in NativeModules.all where isOn(manifest.id) { startBuiltin(manifest.id) }
        }
        marketModules = ModuleMarketStore(root: ModuleMarketStore.defaultRoot(), keys: ModuleSigningKeys.production).installed().map(\.manifest)
        declarative.loadIfNeeded(defaults: defaults)
        if !declarative.installed.isEmpty { revision += 1 }
        // `thermo dev run` (#48) rebuilt a module in the development directory: read that directory again.
        // The notification carries nothing; only the folder the person configured is ever read.
        if updatesAppMenu {
            developmentReload = DistributedNotificationCenter.default().addObserver(forName: DevReload.notification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reloadDevelopmentModules() }
            }
        }
        manager.onChange = { [weak self] _ in self?.refresh() }
        manager.kernel = { ModuleKernel.make(for: $0) }
        Task { @MainActor in
            let defaults = self.defaults
            await manager.load { Self.stored($0, in: defaults) }
            for problem in manager.problems { NSLog("Thermo module refused: %@", problem) }
            loaded = true
            refresh()
        }
    }

    private func refresh() {
        let now = manager.modules
        for status in now where !status.enabled && status.phase == .stopped && status.pid == nil {
            if stopProgress[status.manifest.id] == .waiting {stopProgress[status.manifest.id] = .processExited}
        }
        for status in now where status.suspended && Self.stored(status.manifest, in: defaults) {
            // Remember it, so a relaunch does not start the crash loop again; other modules are untouched.
            defaults.set(false, forKey: Self.key(status.manifest.id))
            switchIssues[status.manifest.id] = tr("Switched off after crashing %1$@ times in a row. Switch it on again to retry.", String(status.crashes == 0 ? ModuleLifecycle.Timing().suspendAfter : status.crashes))
            NSLog("Thermo module suspended after repeated crashes: %@", status.manifest.id)
        }
        if now != statuses {
            statuses = now
            if updatesAppMenu, NSApp != nil { installStandardMenus(center: self) }
        }
    }

    /// The sidebar's module rows: page entries of the modules that are on, in bundle order.
    var pages: [Page] {
        (visibleStatuses.filter(\.enabled).map(\.manifest) + declarative.manifests.filter { isOn($0.id) }).flatMap { manifest in
            let shown = manifest.localized(L10n.current.rawValue)
            return shown.entries.filter { $0.kind == .page }.map { Page(module: shown, entry: $0) }
        }
    }

    /// Third-party modules described as data (#47); off until the person switches them on.
    let declarative: DeclarativeModules
    func isDeclarative(_ id: String) -> Bool { declarative.manifest(id) != nil }

    struct PageGroup: Identifiable {
        let module: ModuleManifest
        let pages: [Page]
        var id: String { module.id }
    }
    var pageGroups: [PageGroup] {
        (visibleStatuses.filter(\.enabled).map(\.manifest) + declarative.manifests.filter { isOn($0.id) }).compactMap { original in
            let manifest = original.localized(L10n.current.rawValue)
            let entries = pages.filter { $0.module.id == manifest.id }
            return entries.isEmpty ? nil : .init(module: manifest, pages: entries)
        }
    }

    /// The page `--page module:<id>[:<entry>]` names, if that module is on.
    func page(module: String, entry: String) -> Page? {
        pages.first { $0.module.id == module && (entry.isEmpty ? $0.entry.parent == nil : $0.entry.id == entry) }
    }

    /// Whether a module is on. A built-in feature is known at once; a module in its own process once it has been read.
    /// WebAssembly modules installed from the module market. Off until the person switches them on.
    @Published private(set) var marketModules: [ModuleManifest] = []
    func reloadMarketModules(_ manifests: [ModuleManifest]) {
        let changed = Set(manifests.map(\.id)) != Set(marketModules.map(\.id))
        marketModules = manifests
        // An installed, updated or removed package changes what gets drawn.
        if changed || manifests.contains(where: { m in declarative.manifest(m.id)?.version != m.version }) { declarative.reload(defaults: defaults) }
        revision += 1
    }

    func isOn(_ id: String) -> Bool {
        if let builtin = NativeModules.manifest(id) { return Self.stored(builtin, in: defaults) }
        if let market = marketModules.first(where: { $0.id == id }) { return Self.stored(market, in: defaults) }
        if let described = declarative.manifest(id) { return Self.stored(described, in: defaults) }
        return statuses.first { $0.manifest.id == id }?.enabled ?? false
    }

    /// Whether anything may lead to `page`: always for Thermo's own pages, otherwise only while the module is on.
    func shows(_ page: MainPage) -> Bool {
        guard let module = page.module else { return true }
        return NativeModules.manifest(module) == nil ? true : isOn(module)
    }

    /// Every module with its switch, built-in features first.
    typealias FeatureSwitch = (manifest: ModuleManifest, enabled: Bool, builtin: Bool)
    var switches: [FeatureSwitch] {
        NativeModules.all.map { ($0, isOn($0.id), true) } + visibleStatuses.map { ($0.manifest, $0.enabled, false) }
            + marketModules.map { ($0, isOn($0.id), false) }
            + declarative.manifests.filter { described in !marketModules.contains { $0.id == described.id } }.map { ($0, isOn($0.id), false) }
    }

    struct NavigationPage: Identifiable {
        let module: ModuleManifest
        let entry: ModuleManifest.Entry
        let target: MainPage
        let builtin: Bool
        var id: String { module.id + ":" + entry.id }
        var title: String { builtin ? tr(entry.title) : entry.title }
        var moduleTitle: String { builtin ? tr(module.name) : module.name }
        var navigationTitle: String {
            module.entries.filter { $0.kind == .page && $0.parent == nil }.count == 1 && entry.parent == nil ? moduleTitle : title
        }
        var symbol: String { entry.symbol ?? module.symbol }
    }
    var activeManifests: [ModuleManifest] {
        NativeModules.all.filter { isOn($0.id) } + visibleStatuses.filter(\.enabled).map(\.manifest) + declarative.manifests.filter { isOn($0.id) }
    }
    var navigationConflicts: [ModuleNavigation.Conflict] { ModuleNavigation.conflicts(activeManifests) }
    func navigationIssue(_ id: String, conflicts: [ModuleNavigation.Conflict]? = nil) -> String? {
        guard let conflict = (conflicts ?? navigationConflicts).first(where: { $0.module == id }) else { return nil }
        guard let owner = conflict.owner else {
            return tr("Command-%1$@ belongs to Thermo's built-in navigation.", conflict.key)
        }
        let name = NativeModules.manifest(owner).map { tr($0.name) }
            ?? statuses.first { $0.manifest.id == owner }?.manifest.localized(L10n.current.rawValue).name ?? owner
        return tr("Command-%1$@ is already used by %2$@. Switch that feature off first.", conflict.key, name)
    }
    var navigationPages: [NavigationPage] {
        let native = NativeModules.all.filter{isOn($0.id)}.flatMap{manifest in
            manifest.entries.compactMap{entry->NavigationPage? in
                guard entry.kind == .page,let route=try? ShellNativeCatalog.catalog.normalize(.init(manifest.id,entry.id)) else{return nil}
                return .init(module:manifest,entry:entry,target:.native(route),builtin:true)
            }
        }
        return native + pages.map { .init(module: $0.module, entry: $0.entry, target: $0.target, builtin: false) }
    }
    var rootPages: [NavigationPage] { navigationPages.filter { $0.entry.parent == nil } }
    func navigationKey(_ target: MainPage) -> String? {
        let identity: String
        if let native = NativeModules.page(target) { identity = native.module.id + ":" + native.entry.id }
        else if case let .module(id, entry) = target, let page = page(module: id, entry: entry) { identity = page.id }
        else { return nil }
        guard let page = navigationPages.first(where: { $0.id == identity }), let key = page.entry.navigationKey,
              !navigationConflicts.contains(where: { $0.module == page.module.id && $0.key == key }) else { return nil }
        return key
    }
    func rootPage(_ module: String) -> MainPage? {
        rootPages.first { $0.module.id == module }?.target
    }
    func legacyMenuPage(_ key: String) -> NavigationPage? {
        guard let old = NativeModules.legacyMenuEntry(key), isOn(old.module.id), let target = old.target else { return nil }
        return .init(module: old.module, entry: old.entry, target: target, builtin: true)
    }

    /// What a feature costs right now, as far as the system can tell it apart.
    /// Built-in features run inside Thermo, so only Thermo's own total is real; an isolated module has its own process.
    enum Usage: Equatable {
        case off
        case shared(thermo: ModuleUsage?)
        case process(ModuleUsage)
        case notRunning
    }
    func usage(_ id: String, builtin: Bool, read: (pid_t) -> ModuleUsage? = { ModuleUsage.read($0) }) -> Usage {
        guard isOn(id) else { return .off }
        if builtin { return .shared(thermo: read(getpid())) }
        guard let pid = statuses.first(where: { $0.manifest.id == id })?.pid, let usage = read(pid) else { return .notRunning }
        return .process(usage)
    }

    private var developmentReload: NSObjectProtocol?

    /// Re-reads the development directory and redraws pages of the reloaded modules.
    func reloadDevelopmentModules() {
        defaults.synchronize()
        declarative.reload(defaults: defaults)
        revision += 1
        if updatesAppMenu, NSApp != nil { installStandardMenus(center: self) }
    }

    func setEnabled(_ id: String, _ on: Bool) {
        guard !changing.contains(id) else { return }
        var finish: NativeModules.FinishStop?
        if !on, NativeModules.manifest(id) != nil {
            do {
                let external=try commandHome.map{try ModuleCommandLease.quiesce(feature:id,home:$0)}
                let own=try prepareBuiltinStop(id)
                if let external {
                    finish = {
                        if let own {await own()}
                        await external.waitForReaders()
                        external.release()
                    }
                } else {finish=own}
            } catch ModuleCommandLease.Failure.busy {
                let reason=tr("Wait for this feature’s current command to finish before switching it off.")
                switchIssues[id]=reason;stopProgress[id] = .refused(reason);return
            } catch let error as NativeModules.StopRefused {
                switchIssues[id]=error.description;stopProgress[id] = .refused(error.description);return
            } catch {switchIssues[id]=error.localizedDescription;stopProgress[id] = .refused(error.localizedDescription);return}
        }
        switchIssues[id] = nil
        stopProgress[id] = on ? nil:.waiting
        if finish != nil { changing.insert(id) }
        defaults.set(on, forKey: Self.key(id))
        if NativeModules.manifest(id) != nil {
            if on { startBuiltin(id) }
            revision += 1
            // The View menu and its shortcuts list pages too.
            if updatesAppMenu, NSApp != nil { installStandardMenus(center: self) }
        } else if isDeclarative(id) {
            if !on { declarative.stop(id); stopProgress[id] = .processExited }
            revision += 1
            if updatesAppMenu, NSApp != nil { installStandardMenus(center: self) }
        } else if marketModules.contains(where: { $0.id == id }) {
            // A WebAssembly module runs only for the length of a call, so nothing is left running.
            revision += 1
            if !on { stopProgress[id] = .processExited }
        } else {
            manager.setEnabled(id,on)
            if !on,let status=manager.modules.first(where:{$0.manifest.id==id}),status.phase == .stopped,status.pid == nil {stopProgress[id] = .processExited}
        }
        // A module that was switched off is in no entry point, the open page included.
        if !on, MainWindow.state.page.module == id { MainWindow.state.page = shows(.overview) ? .overview : .settings }
        if let finish {
            Task { @MainActor in
                await finish()
                changing.remove(id)
                stopProgress[id] = .nativeFinished
            }
        } else if !on,NativeModules.manifest(id) != nil {
            stopProgress[id] = .nativeFinished
        }
    }
}

/// A module's page: drawn by the module in its own process, embedded here. The module runs while
/// the page is shown and may be stopped once it is left.
struct ModulePageView: View {
    @ObservedObject var center: ModuleCenter
    let module: String
    let entry: String

    var body: some View {
        if !center.loaded {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let page = center.page(module: module, entry: entry), let scene = page.entry.scene,
                  center.isDeclarative(module), let model = center.declarative.model(module: module, scene: scene) {
            DeclarativePageView(model: model, fallbackTitle: page.entry.title).id(page.id + "#\(center.declarative.generation)")
        } else if let page = center.page(module: module, entry: entry), let scene = page.entry.scene {
            ModuleSceneView(manager: center.manager, module: module, scene: scene).id(page.id)
                .padding(.top, 28)   // Clear of the window's title bar buttons.
        } else { ModuleOffView() }
    }
}

/// What a page shows when something still leads to a feature that is switched off.
struct ModuleOffView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "puzzlepiece.extension").font(.system(size: 36, weight: .light)).foregroundStyle(Theme.textSecondary)
            Text(tr("This feature is switched off.")).font(Theme.heading)
            Text(tr("Switch it on in Settings to use it.")).font(Theme.body).foregroundStyle(Theme.textSecondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ModuleSceneView: NSViewControllerRepresentable {
    let manager: ModuleManager
    let module: String
    let scene: String

    final class Coordinator {
        let manager: ModuleManager
        var scene: ModuleManager.Scene?
        init(manager: ModuleManager) { self.manager = manager }
    }
    func makeCoordinator() -> Coordinator { Coordinator(manager: manager) }

    func makeNSViewController(context: Context) -> NSViewController {
        guard let attached = try? manager.attach(module, scene: scene) else { return NSViewController() }
        context.coordinator.scene = attached
        return attached.controller
    }
    func updateNSViewController(_ controller: NSViewController, context: Context) {}
    static func dismantleNSViewController(_ controller: NSViewController, coordinator: Coordinator) {
        // SwiftUI calls this on the main thread.
        MainActor.assumeIsolated {
            if let scene = coordinator.scene { coordinator.manager.detach(scene); coordinator.scene = nil }
        }
    }
}

/// One switch and declared-access disclosure per module; never opens its feature model.
struct ModuleSwitches: View {
    @ObservedObject var center: ModuleCenter
    let switches: [ModuleCenter.FeatureSwitch]
    let terms: [String]
    @State private var showingMenu: NativeUIEntryRef?
    @State private var activity: ModuleManifest?
    @State private var expanded=Set<String>()
    var body: some View {
        let pages = Dictionary(grouping: center.navigationPages, by: { $0.module.id })
            .mapValues { FeatureCatalogSearch.launchPages($0, terms: terms) }
        let conflicts = center.navigationConflicts
        ForEach(Array(switches.enumerated()), id: \.element.manifest.id) { index, status in
            let id = status.manifest.id
            let manifest = status.manifest.localized(L10n.current.rawValue)
            let title = status.builtin ? tr(status.manifest.name) : manifest.name
            let description = status.builtin ? tr(status.manifest.summary) : manifest.summary
            let isExpanded = expanded.contains(id)
            if index > 0 { InspectorDivider(inset: 58) }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Theme.Space.m) {
                    Button {
                        if isExpanded { expanded.remove(id) } else { expanded.insert(id) }
                    } label: {
                        HStack(spacing: Theme.Space.m) {
                            IconTile(symbol: status.manifest.symbol, color: status.enabled ? Theme.accent : Theme.textSecondary, size: 30)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Text(title).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                                        .rotationEffect(.degrees(isExpanded ? 90 : 0)).foregroundStyle(Theme.textTertiary)
                                }
                                if !description.isEmpty {
                                    Text(description).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(title + ", " + tr("Access and stop details"))
                    .accessibilityValue(tr(isExpanded ? "Expanded" : "Collapsed"))
                    .accessibilityIdentifier("module-center-details-" + id)
                    if status.enabled {
                        launchControl(for: id, pages: pages[id] ?? [])
                            .controlSize(.small).fixedSize().accessibilityIdentifier("module-center-open-" + id)
                    }
                    Toggle("", isOn: Binding(get: { status.enabled }, set: { on in
                        center.setEnabled(id, on)
                        if !on { expanded.insert(id) }
                    }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).accessibilityLabel(title)
                    .accessibilityIdentifier("module-center-toggle-" + id)
                    .disabled(center.changing.contains(id))
                }
                .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
                if let issue = center.switchIssues[id] ?? center.navigationIssue(id, conflicts: conflicts) {
                    Text(issue).font(Theme.secondary).foregroundStyle(Theme.caution)
                        .padding(.leading, 58).padding(.trailing, Theme.Space.l).padding(.bottom, Theme.Space.s)
                }
                if center.changing.contains(id) {
                    Text(tr("stopping…")).font(Theme.secondary).foregroundStyle(Theme.caution)
                        .padding(.leading, 58).padding(.bottom, Theme.Space.s)
                }
                if isExpanded {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        ModuleUsageLine(center: center, id: id, builtin: status.builtin, enabled: status.enabled)
                        ModuleCapabilityDetails(manifest: status.manifest, builtin: status.builtin)
                        if let progress = center.stopProgress[id] { ModuleStopDetails(center: center, id: id, progress: progress) }
                        Button(tr("Access records")) { activity = manifest }
                            .buttonStyle(.link)
                            .accessibilityLabel(tr("Access records for %1$@", title))
                            .accessibilityIdentifier("module-center-activity-" + id)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 58).padding(.trailing, Theme.Space.l).padding(.bottom, Theme.Space.m)
                }
            }

        }
        .sheet(item: Binding(get: { activity.map(ActivityTarget.init) }, set: { activity = $0?.manifest })) { target in
            ModuleActivityView(manifest: target.manifest) { activity = nil }
        }
    }
    private var openLabel: some View {
        HStack(spacing: 4) {
            Text(tr("Open"))
            Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func launchControl(for id: String, pages: [ModuleCenter.NavigationPage]) -> some View {
        if let first = pages.first {
            if pages.count == 1 {
                Button { MainWindow.show(first.target) } label: { openLabel }
                    .buttonStyle(PillButtonStyle(.inline))
                    .help(tr("Open %@", first.title))
                    .accessibilityLabel(tr("Open %@", first.title))
            } else {
                Menu {
                    ForEach(pages) { page in
                        Button(page.title) { MainWindow.show(page.target) }
                    }
                } label: {
                    Text(tr("Open"))
                } primaryAction: {
                    MainWindow.show(first.target)
                }
                .menuStyle(.borderlessButton).foregroundStyle(Theme.accent).fixedSize()
            }
        } else if let tool = ShellTool.owning(id) {
            Button { MainWindow.show(tool: tool) } label: { openLabel }
                .buttonStyle(PillButtonStyle(.inline))
        } else if let entry = ShellNativeCatalog.catalog.menuEntries.first(where: { $0.ref.module == id }) {
            Button {
                if entry.hasContent {
                    showingMenu = entry.ref
                } else {
                    ShellState.shared.nativeFeatures.activate(entry.ref)
                }
            } label: { openLabel }
            .buttonStyle(PillButtonStyle(.inline))
            .popover(isPresented: Binding(get: { showingMenu == entry.ref }, set: { if !$0 { showingMenu = nil } })) {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    NativeFeatureMenuView(ref: entry.ref, placement: .popover, onSelect: { showingMenu = nil })
                }
                .padding()
            }
        }
    }

}

private struct ActivityTarget: Identifiable {
    let manifest: ModuleManifest
    var id: String { manifest.id }
}


struct ModuleSettingsControls: View {
    @ObservedObject var center: ModuleCenter
    let models: ShellState
    var body: some View {
        ForEach(NativeModules.all.filter{center.isOn($0.id)},id:\.id) {manifest in
            ForEach(manifest.entries.filter{$0.kind == .settingsItem},id:\.id) {entry in
                InspectorDivider(inset:46)
                models.nativeFeatures.inlineSettings(.init(manifest.id,entry.id))
            }
        }
        ForEach(center.visibleStatuses.filter(\.enabled), id: \.manifest.id) { status in
            ForEach(status.manifest.entries.filter { $0.kind == .settingsItem }, id: \.id) { entry in
                if let scene = entry.scene {
                    InspectorDivider(inset: 46)
                    ModuleSceneView(manager: center.manager, module: status.manifest.id, scene: scene)
                        .frame(minHeight: 180, maxHeight: 360)
                }
            }
        }
    }
}

struct ModulePanelLinks: View {
    @ObservedObject private var center = ModuleCenter.shared
    var body: some View {
        let roots = center.rootPages
        if !roots.isEmpty {
            Menu {
                ForEach(roots) { item in
                    Button { MainWindow.show(item.target) } label: {
                        Label(item.navigationTitle, systemImage: item.symbol)
                    }
                }
            } label: { Label(tr("Features"), systemImage: "square.grid.2x2") }
            .menuStyle(.borderlessButton).fixedSize().help(tr("Features"))
        }
    }
}
