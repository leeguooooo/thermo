import ThermoUI
import NativeFeatureAPI
import AgentCore
import AppKit
import SwiftUI
import ThermoL10n

/// The leeguooooo marketplace. Reads when the page opens; changes run only from a click here.
@MainActor
final class PluginsModel: ObservableObject {
    @Published private(set) var records: [PluginRecord] = []
    @Published private(set) var loading = false
    @Published private(set) var checkingUpdates = false
    @Published private(set) var usingCachedCopy = false
    @Published private(set) var loaded = false
    @Published private(set) var useMissing = false
    @Published private(set) var claudeMissing = false
    @Published private(set) var working: String?
    @Published var message: String?
    private var marketplace: Marketplace?
    private var use = UseManagerState()
    private var installed: [InstalledPlugin] = []
    private var revision = UUID()
    private var lastLoad: Date?
    let work=FeatureTasks()
    private let fetch:@Sendable () async->Data?
    private let readState:@Sendable (UseManagerState) async->(UseManagerState,Bool,Bool,[InstalledPlugin])
    private let check:@Sendable () async->String?
    private let perform:@Sendable ([StoreCommand]) async->String?
    private let marketplaceKnown:()->Bool
    private let cache:StoreCache
    init(enabled:@escaping ()->Bool = {true},cache:StoreCache = StoreCache(),
         marketplaceKnown:@escaping ()->Bool = {ClaudePlugins.marketplaceKnown()},
         fetch:@escaping @Sendable () async->Data? = {await StoreFetch.data(Marketplace.url)},
         readState:@escaping @Sendable (UseManagerState) async->(UseManagerState,Bool,Bool,[InstalledPlugin]) = PluginsModel.localState,
         check:@escaping @Sendable () async->String? = PluginsModel.updates,
         perform:@escaping @Sendable ([StoreCommand]) async->String? = PluginsModel.commands) {
        work.enabled=enabled;self.cache=cache;self.fetch=fetch;self.readState=readState;self.check=check;self.perform=perform;self.marketplaceKnown=marketplaceKnown
    }
    private static let cacheName = "marketplace.json"

    func open() {
        guard work.acceptsWork else{return}
        if let lastLoad, Date().timeIntervalSince(lastLoad) < 600 { return }
        refresh()
    }

    func refresh() {
        guard work.acceptsWork,!loading, working == nil else { return }
        loading = true
        revision = UUID()
        let cache = cache
        work.runOnMain { [self] in
            let fetched = await fetch()
            guard work.acceptsWork else{return}
            if let fetched, let market = Marketplace.decode(fetched) {
                cache.write(fetched, as: Self.cacheName)
                marketplace = market
                lastLoad = Date()
                usingCachedCopy = false
            } else {
                lastLoad = nil
                if marketplace == nil { marketplace = cache.read(Self.cacheName).flatMap(Marketplace.decode) }
                usingCachedCopy = marketplace != nil
            }
            await readLocalState()
            guard work.acceptsWork else{return}
            loading = false
            loaded = true
            checkForUpdates()
        }
    }

    /// Plugin versions and `use` state, off the main thread: `use status` starts Python.
    private func readLocalState() async {
        let (state,useFound,claudeFound,installed)=await readState(UseManagerState())
        guard work.acceptsWork else{return}
        use = state
        self.installed = installed
        useMissing = !useFound
        claudeMissing = !claudeFound
        if let marketplace { records = PluginRecords.build(marketplace, installed: installed, use: use) }
    }

    private func checkForUpdates() {
        guard work.acceptsWork, !checkingUpdates, !useMissing, marketplace != nil else { return }
        let started = revision
        checkingUpdates=true
        work.runOnMain { [self] in
            let output=await check()
            guard work.acceptsWork else{return}
            checkingUpdates=false
            guard !loading, working == nil else { return }
            guard revision == started else { checkForUpdates(); return }
            guard let output, let marketplace else { return }
            use.read(check: Data(output.utf8))
            records = PluginRecords.build(marketplace, installed: installed, use: use)
        }
    }

    private nonisolated static func localState(_ previous:UseManagerState) async->(UseManagerState,Bool,Bool,[InstalledPlugin]) {
        await Task.detached(priority:.userInitiated) {
            var state=previous
            let bin=CommandRunner.findExecutable("use")
            if let bin,let result=execute(bin,["status","--json"],directory:nil,timeout:30,captureError:false),result.status==0 {state.read(status:Data(result.output.utf8))}
            return (state,bin != nil,CommandRunner.findExecutable("claude") != nil,ClaudePlugins.installed())
        }.value
    }
    private nonisolated static func updates() async->String? {
        await Task.detached(priority:.utility) {
            guard let bin=CommandRunner.findExecutable("use") else{return nil as String?}
            return execute(bin,["update","--check","--json"],directory:nil,timeout:120,captureError:false)?.output
        }.value
    }

    func canUpdate(_ record: PluginRecord) -> Bool { PluginCommands.update(record, use: useMissing ? nil : use) != nil }

    func install(_ record: PluginRecord) {
        guard work.acceptsWork, !loading, working == nil else { return }
        run(record.plugin.name, PluginCommands.install(record.plugin, marketplaceKnown: marketplaceKnown()))
    }

    func update(_ record: PluginRecord) {
        guard let steps = PluginCommands.update(record, use: useMissing ? nil : use) else { return }
        run(record.plugin.name, steps)
    }

    func uninstall(_ record: PluginRecord) {
        guard let steps = PluginCommands.uninstall(record) else { return }
        run(record.plugin.name, steps)
    }

    /// Runs only from the confirm button, after the page has shown the command.
    func installUse() {
        guard work.acceptsWork, !loading, working == nil else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-use-install-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return }
        let script = folder.appendingPathComponent("install-use.sh").path
        run("use", [PluginCommands.downloadUseInstaller(to: script), PluginCommands.runUseInstaller(at: script)]) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func run(_ name: String, _ steps: [StoreCommand], finally cleanup: @escaping @Sendable () -> Void = {}) {
        guard work.acceptsWork, !loading, working == nil else { return }
        revision = UUID()
        working = name
        message = nil
        work.runOnMain { [self] in
            let failure=await perform(steps)
            cleanup()
            working = nil
            message = failure.map { tr("%1$@: %2$@", name, $0) } ?? tr("%1$@ finished. Restart Claude Code to apply plugin changes.", name)
            lastLoad = nil
            refresh()
        }
    }

    var canStopFeature:Bool {working == nil}
    func stopFeature(){work.stop()}
    func finishFeatureStop() async {
        await work.finish();records=[];marketplace=nil;use=UseManagerState();installed=[];lastLoad=nil
        loading=false;checkingUpdates=false;loaded=false;usingCachedCopy=false;message=nil
    }
    private nonisolated static func commands(_ steps:[StoreCommand]) async->String? {
        await Task.detached(priority:.userInitiated) { () -> String? in
                for step in steps {
                    let binary: String?
                    switch step.tool {
                    case .claude: binary = CommandRunner.findExecutable("claude")
                    case .use: binary = CommandRunner.findExecutable("use")
                    case let .path(path): binary = path
                    }
                    guard let binary else { return tr("The required command was not found.") }
                    guard let result = Self.execute(binary, step.arguments, directory: step.directory, timeout: 600, captureError: true) else {
                        return tr("The command did not finish.")
                    }
                    if result.status == 75 { return tr("Another upgrade is running. Try again when it finishes.") }
                    // `marketplace update` is best effort: a stale list must not block the install.
                    if result.status != 0, !(step.arguments.starts(with: ["plugin", "marketplace", "update"])) {
                        return StoreText.clean(result.output, limit: 300) ?? tr("The command failed.")
                    }
                }
                return nil
        }.value
    }

    private nonisolated static func execute(_ binary: String, _ arguments: [String], directory: String?, timeout: TimeInterval, captureError: Bool) -> CommandRunner.Result? {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", environment["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        let result = CommandRunner.run(binary, arguments: arguments, directory: directory, environment: environment, timeout: timeout, captureError: captureError)
        return result.timedOut || result.cancelled ? nil : result
    }
}

struct PluginsPage: View {
    @ObservedObject var model: PluginsModel
    let openDiagnostics: () -> Void
    @State private var removing: PluginRecord?
    @State private var confirmUse = false
    @State private var query = ""

    var body: some View {
        WindowPage(title: tr("Plugin marketplace"), subtitle: tr("Plugins from the leeguooooo marketplace for Claude Code"), trailing: {
            HStack(spacing: 8) {
                if model.loading && !model.records.isEmpty {
                    ProgressView().controlSize(.small).help(tr("Loading the marketplace…"))
                } else if model.checkingUpdates {
                    ProgressView().controlSize(.small).help(tr("Checking for updates…"))
                }
                Button(tr("Installed plugin diagnostics")) { openDiagnostics() }
                    .buttonStyle(PillButtonStyle()).controlSize(.small).fixedSize()
                if !model.records.isEmpty {
                    Button { model.refresh() } label: { Image(systemName: "arrow.clockwise").glyphTarget() }
                        .buttonStyle(.borderless).help(tr("Refresh")).accessibilityLabel(tr("Refresh"))
                        .disabled(model.loading || model.working != nil)
                }
            }
        }) {
            if let message = model.message { NoticeBanner(text: message, dismiss: { model.message = nil }) }
            if let working = model.working { NoticeBanner(text: tr("Working on %1$@…", working), busy: true) }
            if model.usingCachedCopy { NoticeBanner(text: tr("Could not reach the marketplace. Showing the last saved copy.")) }
            if model.records.isEmpty {
                if model.loaded && !model.loading {
                    InspectorPanel {
                        VStack(alignment: .leading, spacing: Theme.Space.s) {
                            Label(tr("Marketplace unavailable"), systemImage: "puzzlepiece.extension")
                                .font(Theme.heading).foregroundStyle(Theme.textPrimary)
                            Text(tr("Check the connection and refresh."))
                                .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                            Button { model.refresh() } label: { Label(tr("Retry"), systemImage: "arrow.clockwise") }
                                .buttonStyle(PillButtonStyle()).controlSize(.small)
                                .disabled(model.working != nil)
                        }.padding(Theme.Space.l)
                    }
                } else {
                    NoticeBanner(text: tr("Loading the marketplace…"), busy: true)
                }
            } else {
                if model.claudeMissing { NoticeBanner(text: tr("Claude Code was not found, so plugins cannot be installed from here.")) }
                SearchField(text: $query)
                let visible = matchingRecords
                if visible.isEmpty {
                    EmptyState(symbol: "magnifyingglass", title: tr("No matching items"))
                } else {
                    InspectorPanel {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(visible.enumerated()), id: \.element.id) { index, record in
                                if index > 0 { InspectorDivider(inset: Theme.Space.m) }
                                row(record)
                            }
                        }
                    }
                }
            }
            if model.useMissing { useInstaller }
        }
        .onAppear { model.open() }
        .confirmationDialog(tr("Uninstall %1$@?", removing?.plugin.name ?? ""), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { record in
            Button(tr("Uninstall"), role: .destructive) { model.uninstall(record) }
            Button(tr("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(tr("This removes the Claude Code plugin. A command-line tool installed separately stays."))
        }
        .confirmationDialog(tr("Install the use manager?"), isPresented: $confirmUse) {
            Button(tr("Install")) { model.installUse() }
            Button(tr("Cancel"), role: .cancel) {}
        } message: {
            Text(PluginCommands.useInstallerDisplay)
        }
    }

    private var matchingRecords: [PluginRecord] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return model.records }
        return model.records.filter { record in
            let category = record.plugin.category.map { StoreCategory.title($0, localize: { tr($0) }) }
            return [record.plugin.name, record.plugin.description, category, record.plugin.category]
                .contains { $0?.localizedCaseInsensitiveContains(text) == true }
        }
    }

    var useInstaller: some View {
        InspectorPanel {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                HStack(spacing: Theme.Space.s) {
                    Label(tr("The use manager is not installed"), systemImage: "terminal")
                        .font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Button(tr("Install use…")) { confirmUse = true }
                        .buttonStyle(PillButtonStyle()).controlSize(.small)
                        .disabled(model.working != nil || model.loading)
                }
                DisclosureGroup(tr("Details")) {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        Text(tr("It keeps the *-use tools up to date. Thermo downloads and runs this script only after you confirm:"))
                            .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        Text(verbatim: PluginCommands.useInstallerDisplay)
                            .font(Theme.mono).textSelection(.enabled)
                    }.padding(.top, Theme.Space.xs)
                }.font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }.padding(Theme.Space.m)
        }
    }

    func row(_ record: PluginRecord) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: record.plugin.name).font(.system(size: 13, weight: .medium))
                    if let version = record.plugin.version {
                        Text(verbatim: version).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                    }
                    if let category = record.plugin.category {
                        Text(verbatim: StoreCategory.title(category,localize:{tr($0)})).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    }
                }
                if let description = record.plugin.description {
                    Text(verbatim: description).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(3)
                }
                // The Install button already says that it is not installed.
                if record.state != .notInstalled || record.install != nil {
                    Text(status(record)).font(Theme.caption).foregroundStyle(statusColor(record))
                }
            }
            Spacer(minLength: 8)
            actions(record)
        }.padding(12)
    }

    @ViewBuilder func actions(_ record: PluginRecord) -> some View {
        HStack(spacing: 6) {
            if let homepage = record.plugin.homepage {
                Button { NSWorkspace.shared.open(homepage) } label: { Image(systemName: "safari").glyphTarget() }
                    .buttonStyle(.borderless).help(tr("Open homepage")).accessibilityLabel(tr("Open homepage"))
            }
            if case .updateAvailable = record.state, model.canUpdate(record) {
                Button(tr("Update")) { model.update(record) }
                    .buttonStyle(PillButtonStyle(prominent: true)).controlSize(.small).fixedSize()
            }
            if record.install == nil {
                Button(tr("Install")) { model.install(record) }
                    .buttonStyle(PillButtonStyle()).controlSize(.small).fixedSize().disabled(model.claudeMissing)
            } else if PluginCommands.uninstall(record) != nil {
                Button(tr("Uninstall")) { removing = record }
                    .buttonStyle(PillButtonStyle()).controlSize(.small).fixedSize()
            }
        }.disabled(model.working != nil || model.loading)
    }

    func status(_ record: PluginRecord) -> String {
        let current = record.installedVersion ?? tr("unknown version")
        let scope = record.install == nil && record.cliVersion != nil ? " · " + tr("command-line tool only") : ""
        switch record.state {
        case .notInstalled: return tr("Not installed")
        case .installed: return tr("Installed %1$@", current) + scope
        case let .updateAvailable(latest):
            // The plugin can be current while its command-line tool lags; say which one the update is for.
            if let cli = record.cliVersion, let plugin = record.install?.version, !StoreVersion.isNewer(latest, than: plugin) {
                return tr("Command-line tool update: %1$@ → %2$@", cli, latest)
            }
            return tr("Update available: %1$@ → %2$@", current, latest) + scope
        }
    }

    func statusColor(_ record: PluginRecord) -> Color {
        switch record.state {
        case .notInstalled: return Theme.textTertiary
        case .installed: return .green
        case .updateAvailable: return .orange
        }
    }
}
