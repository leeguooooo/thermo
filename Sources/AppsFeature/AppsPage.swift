import ThermoL10n
import ThermoUI
import NativeFeatureAPI
import AgentCore
import AppKit
import CleanKit
import SwiftUI

enum AppsTab: String, Hashable, CaseIterable {
    case installed, leftovers, startup, updates, store

    var title: String {
        switch self {
        case .installed: return tr("Apps")
        case .leftovers: return tr("Leftovers")
        case .startup: return tr("Startup items")
        case .updates: return tr("Updates")
        case .store: return tr("Store")
        }
    }
}

struct SoftwareTabPicker: View {
    @Binding var tab: AppsTab
    var body: some View {
        ThermoTabs(selection: $tab, options: AppsTab.allCases.map { ($0, $0.title) }, size: .navigation, label: tr("Show"))
    }
}

struct OrphanRemovalReview: Identifiable, Sendable {
    let id = UUID()
    let items: [OrphanData]
}

/// Installed apps with their files, and data left behind by apps that are gone. Everything removed
/// goes to the Trash after a confirmation that lists every path.
@MainActor
final class AppsModel: ObservableObject {
    let work = FeatureTasks()
    @Published private(set) var apps: [InstalledApp] = []
    @Published private(set) var measured = 0
    @Published private(set) var loading = false
    @Published private(set) var sizeNotice: String?
    @Published private(set) var running: Set<String> = []
    @Published private(set) var lastOpened: [String: Date] = [:]
    @Published private(set) var orphans: [OrphanData]?
    @Published private(set) var orphanIssues: [OrphanScanIssue] = []
    @Published private(set) var orphanScanComplete = false
    @Published private(set) var scanningOrphans = false
    @Published var selectedOrphans: Set<String> = []
    @Published private(set) var orphanFailures: [String: [String: String]] = [:]
    @Published var orphanReview: OrphanRemovalReview?
    @Published private(set) var reviewingOrphans = false
    @Published var plan: UninstallPlan?
    @Published private(set) var planning: String?
    @Published private(set) var working = false
    @Published var exitRequested = false
    @Published var outcome: String?
    private var cancellation: ScanCancellation?
    private var reviewCancellation: ScanCancellation?
    private let inventory: @Sendable (ScanCancellation) -> [InstalledApp]
    private let reviewPlan: @Sendable (InstalledApp, [InstalledApp], Bool, ScanCancellation) -> UninstallPlan
    private let remove: @Sendable (UninstallPlan) -> CleanResult
    private let readOrphans: @Sendable (ScanCancellation) -> OrphanScanReport
    private let removeOrphanData: @Sendable ([OrphanData]) -> [CleanResult]
    private let prepareOrphanData: @Sendable ([OrphanData], ScanCancellation) -> [OrphanData]
    private var orphanReviewCancellation: ScanCancellation?
    private var orphanCancellation: ScanCancellation?
    private var orphanInFlight = false
    private var restartOrphans = false
    private(set) var measurementComplete = false
    private let readRunning: @Sendable ([InstalledApp]) -> Set<String>
    private var readingRunning = false, rereadRunning = false

    init(inventory: @escaping @Sendable (ScanCancellation) -> [InstalledApp] = { AppUninstaller.installed(cancellation:$0) }, reviewPlan: @escaping @Sendable (InstalledApp, [InstalledApp], Bool, ScanCancellation) -> UninstallPlan = { app, all, removeApp, token in
        AppUninstaller.plan(app, installed: all, removeApp: removeApp, cancellation: token)
    }, remove: @escaping @Sendable (UninstallPlan) -> CleanResult = { AppUninstaller.uninstall($0) },
       readOrphans: (@Sendable (ScanCancellation) -> [OrphanData])? = nil,
       readOrphanReport: @escaping @Sendable (ScanCancellation) -> OrphanScanReport = { AppUninstaller.orphanReport(minimumBytes: 1 << 20, cancellation: $0) },
       prepareOrphanData: @escaping @Sendable ([OrphanData], ScanCancellation) -> [OrphanData] = { AppUninstaller.reviewOrphans($0, cancellation: $1) },
       removeOrphanData: @escaping @Sendable ([OrphanData]) -> [CleanResult] = { AppUninstaller.removeOrphans($0) },
       readRunning: @escaping @Sendable ([InstalledApp]) -> Set<String> = { AppsModel.runningPaths($0) }) {
        self.inventory = inventory; self.reviewPlan = reviewPlan; self.remove = remove
        self.readOrphans = { token in readOrphans.map { OrphanScanReport(items: $0(token)) } ?? readOrphanReport(token) }
        self.removeOrphanData = removeOrphanData
        self.prepareOrphanData = prepareOrphanData
        self.readRunning = readRunning
    }

    var measuring: Bool { loading }
    var totalBytes: Int64 { apps.reduce(0) { $0 + $1.totalBytes } }
    var totalSizeText: String { AppSize.text(totalBytes, state: AppSize.combined(apps.map(\.totalSizeState), bytes: totalBytes)) }

    func show(_ tab: AppsTab) {
        switch tab {
        case .installed: load(ifEmpty: true); refreshRunning()
        case .leftovers:
            if orphans == nil && (!scanningOrphans || orphanCancellation?.isCancelled == true) { scanOrphans() }
        default: break
        }
    }

    func load(ifEmpty: Bool = false, exact: Bool = false) {
        guard work.acceptsWork else { return }
        guard !working else { return }
        if ifEmpty, measurementComplete || loading { return }
        cancellation?.cancel()
        let token = ScanCancellation()
        cancellation = token
        loading = true
        measurementComplete = false
        measured = 0
        sizeNotice = nil
        let inventory = self.inventory
        work.run(priority: .userInitiated) {
            let found = inventory(token)
            guard !token.isCancelled else { return }
            let indices = Dictionary(found.indices.map { (found[$0].path, $0) }, uniquingKeysWith: { first, _ in first })
            await MainActor.run {
                guard self.cancellation === token else { return }
                self.apps = found
                self.refreshRunning()
            }
            var dates: [String: Date] = [:]
            for app in found {
                guard !token.isCancelled else { return }
                if let item = MDItemCreate(nil, app.path as CFString),
                   let date = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date {
                    dates[app.path] = date
                }
            }
            let lastOpened = dates
            await MainActor.run {
                if self.cancellation === token { self.lastOpened = lastOpened }
            }
            let completed = AppUninstaller.measure(found, cancellation: token, budget: exact ? nil : 60) { app in
                Task { @MainActor in
                    guard self.cancellation === token, let i = indices[app.path] else { return }
                    let previous = self.apps[i]
                    let wasMeasured = previous.relatedDataState != nil && previous.relatedDataState != .unmeasured
                    let isMeasured = app.relatedDataState != nil && app.relatedDataState != .unmeasured
                    if isMeasured != wasMeasured { self.measured += isMeasured ? 1 : -1 }
                    self.apps[i] = app
                }
            }
            await MainActor.run {
                guard self.cancellation === token else { return }
                let latest = Dictionary(completed.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
                self.apps = self.apps.map { latest[$0.path] ?? $0 }
                self.measured = self.apps.filter { $0.relatedDataState != nil && $0.relatedDataState != .unmeasured }.count
                self.loading = false
                self.measurementComplete = !token.isCancelled
                self.sizeNotice = token.isCancelled ? tr("Some sizes are unfinished. Known bytes are lower bounds; resume a full measurement when ready.") : nil
                self.cancellation = nil
            }
        }
    }

    /// Resume an interrupted inventory on the next appearance, retaining results until then.
    func stopMeasuring() {
        let interrupted = loading
        cancellation?.cancel()
        cancellation = nil
        loading = false
        if interrupted { sizeNotice = tr("Some sizes are unfinished. Known bytes are lower bounds; resume a full measurement when ready.") }
    }

    func retire() {
        stopMeasuring()
        reviewCancellation?.cancel()
        plan = nil
        orphanCancellation?.cancel()
        restartOrphans = false
        // Keep planning occupied until the physical read returns; reopening cannot add a worker.
        orphanReviewCancellation?.cancel()
        orphanReview = nil
    }

    func stopFeature() { work.stop(); retire() }
    func finishFeatureStop() async {
        await work.finish()
        readingRunning=false;rereadRunning=false
        apps=[];running=[];lastOpened=[:];orphans=nil;orphanIssues=[];selectedOrphans=[];orphanFailures=[:]
        measured=0;sizeNotice=nil;measurementComplete=false;orphanScanComplete=false
        planning=nil;reviewingOrphans=false;scanningOrphans=false;outcome=nil
    }

    func cancelAppReview() {
        reviewCancellation?.cancel()
        plan = nil
    }

    func cancelOrphanReview() {
        orphanReviewCancellation?.cancel()
        orphanReview = nil
    }

    /// A successful restore changes both installed bundles and their related data.
    /// Retain the list for navigation, but require a fresh inventory on next appearance.
    func invalidateAfterRestore() {
        retire()
        measurementComplete = false
        outcome = nil
        orphans = nil
        orphanIssues = []
        orphanScanComplete = false
        selectedOrphans.removeAll()
        orphanFailures.removeAll()
    }

    nonisolated static func runningPaths(_ apps: [InstalledApp]) -> Set<String> {
        guard !apps.isEmpty else { return [] }
        return AppUninstaller.runningPaths(apps.map(\.path), processes: ProcessTable.current(.init(cpu: false)))
    }

    /// Which listed apps run right now, read off the main thread by one reader at a time. Only the list's
    /// tags and buttons follow it; the review and the removal check the live processes themselves.
    /// `settle`: a quitting app's helpers outlive it for a moment, and one wait covers a burst of notices.
    func refreshRunning(settle: Bool = false) {
        guard work.acceptsWork, !apps.isEmpty else { return }
        guard !readingRunning else { rereadRunning = true; return }
        readingRunning = true
        rereadRunning = false
        let listed = apps, read = readRunning
        work.run(priority: .userInitiated, onSkipped: { self.readingRunning = false }) {
            if settle { try? await Task.sleep(nanoseconds: 700_000_000) }
            let busy = read(listed)
            await MainActor.run {
                self.readingRunning = false
                self.running = busy
                if self.rereadRunning { self.refreshRunning(settle: settle) }
            }
        }
    }

    /// Looks the app's files up again and opens the confirmation.
    func review(_ app: InstalledApp, removeApp: Bool = true) {
        guard work.acceptsWork else { return }
        guard planning == nil, !working, !reviewingOrphans else { return }
        planning = app.path
        let all = apps
        let token = ScanCancellation()
        reviewCancellation = token
        let buildPlan = reviewPlan
        work.run(priority: .userInitiated) {
            let plan = token.isCancelled ? nil : buildPlan(app, all, removeApp, token)
            await MainActor.run {
                guard self.reviewCancellation === token else { return }
                self.planning = nil
                self.reviewCancellation = nil
                if !token.isCancelled { self.plan = plan }
            }
        }
    }

    func uninstall(_ plan: UninstallPlan) {
        guard work.acceptsWork else { return }
        guard !working, !reviewingOrphans else { return }
        stopMeasuring()
        orphanCancellation?.cancel()
        restartOrphans = false
        self.plan = nil
        working = true
        exitRequested = false
        let remove = self.remove
        work.run(priority: .userInitiated) {
            let result = remove(plan)
            await MainActor.run {
                self.working = false
                self.outcome = Self.summary([result])
                self.apps = Self.afterUninstall(self.apps, appPath: plan.app.path, removed: Set(result.removed),
                                               reviewed: result.removed.isEmpty ? nil : plan.app)
            }
        }
    }

    func scanOrphans() {
        guard work.acceptsWork else { return }
        guard !working else { return }
        if reviewingOrphans { restartOrphans = true; return }
        if orphanInFlight { restartOrphans = true; return }
        orphanInFlight = true
        scanningOrphans = true
        let token = ScanCancellation()
        orphanCancellation = token
        let read = readOrphans
        work.run(priority: .userInitiated) {
            let report = read(token)
            await MainActor.run {
                self.orphanInFlight = false
                self.scanningOrphans = false
                self.orphanCancellation = nil
                if self.restartOrphans {
                    self.restartOrphans = false
                    self.scanOrphans()
                    return
                }
                guard !token.isCancelled else { return }
                let found = Self.mergeOrphanReport(report, previous: self.orphans ?? [])
                self.orphans = found
                self.orphanIssues = report.issues
                self.orphanScanComplete = report.complete
                self.selectedOrphans.formIntersection(found.filter { $0.blocked == nil }.map(\.id))
                let current = Set(found.map(\.id))
                self.orphanFailures = self.orphanFailures.filter { current.contains($0.key) }
            }
        }
    }

    var pickedOrphans: [OrphanData] { (orphans ?? []).filter { selectedOrphans.contains($0.id) && $0.blocked == nil } }

    nonisolated static func mergeOrphanReport(_ report: OrphanScanReport, previous: [OrphanData]) -> [OrphanData] {
        guard !report.complete else { return report.items }
        let observed = Set(report.items.map(\.id))
        let retained = previous.filter { !observed.contains($0.id) }.map { item -> OrphanData in
            var item = item
            item.blocked = tr("This scan was incomplete; scan again before removing this data")
            item.dataIdentities = nil
            item.dataTreeIdentities = nil
            return item
        }
        return (report.items + retained).sorted { $0.bytes > $1.bytes }
    }

    func reviewPickedOrphans() {
        guard work.acceptsWork else { return }
        let picked = pickedOrphans
        guard !working, !orphanInFlight, !reviewingOrphans, planning == nil, orphanReview == nil, !picked.isEmpty else { return }
        stopMeasuring()
        let token = ScanCancellation()
        orphanReviewCancellation = token
        reviewingOrphans = true
        let prepare = prepareOrphanData
        work.run(priority: .userInitiated) {
            let ready = prepare(picked, token)
            await MainActor.run {
                self.reviewingOrphans = false
                guard self.orphanReviewCancellation === token else { return }
                self.orphanReviewCancellation = nil
                if self.restartOrphans {
                    self.restartOrphans = false
                    self.scanOrphans()
                    return
                }
                if !token.isCancelled { self.orphanReview = OrphanRemovalReview(items: ready) }
            }
        }
    }

    func removeOrphans(_ picked: [OrphanData]) {
        guard work.acceptsWork else { return }
        guard !working, !orphanInFlight, !reviewingOrphans, planning == nil, !picked.isEmpty else { return }
        orphanReview = nil
        stopMeasuring()
        working = true
        exitRequested = false
        let remove = removeOrphanData
        work.run(priority: .userInitiated) {
            let results = remove(picked)
            await MainActor.run {
                self.working = false
                self.outcome = Self.summary(results)
                self.selectedOrphans.subtract(picked.map(\.id))
                for result in results where result.id.hasPrefix("leftovers:") {
                    let id = String(result.id.dropFirst("leftovers:".count))
                    self.orphanFailures[id] = result.failed.isEmpty ? nil : result.failed
                }
                self.orphans = Self.afterRemoval(self.orphans ?? [], removed: Set(results.flatMap(\.removed)))
            }
        }
    }

    /// The list after an uninstall, without measuring every app again: the app leaves the list once its
    /// bundle is gone; otherwise it stays, without the files that moved.
    nonisolated static func afterUninstall(_ apps: [InstalledApp], appPath: String, removed: Set<String>, reviewed: InstalledApp? = nil) -> [InstalledApp] {
        if removed.contains(appPath) || !FileManager.default.fileExists(atPath: appPath) {
            return apps.filter { $0.path != appPath }
        }
        return apps.map { app in
            guard app.path == appPath else { return app }
            var app = reviewed?.path == appPath ? reviewed! : app
            app.leftovers.removeAll { removed.contains($0.path) }
            return app
        }
    }

    /// Leftovers after a removal, without searching again: moved folders drop out, emptied entries go.
    nonisolated static func afterRemoval(_ orphans: [OrphanData], removed: Set<String>) -> [OrphanData] {
        orphans.compactMap { o in
            var o = o
            o.items.removeAll { removed.contains($0.path) }
            return o.items.isEmpty ? nil : o
        }
    }

    nonisolated static func summary(_ results: [CleanResult]) -> String {
        let bytes = results.reduce(Int64(0)) { $0 + $1.bytes }
        let failed = results.flatMap { $0.failed.map { FS.tilde($0.key) + ": " + $0.value } }
        var text = results.contains(where: { !$0.removed.isEmpty })
            ? tr("Moved %1$@ to the Trash (empty it to get the space back)", AppSize.text(bytes, state: results.contains { $0.bytesIncomplete == true } ? .incomplete : .complete))
            : tr("Nothing was moved to the Trash.")
        if !failed.isEmpty { text += "\n" + tr("Not moved:") + "\n" + failed.prefix(6).joined(separator: "\n") }
        return text
    }
}

enum SoftwareResultFilter: String {
    case all = "All results", available = "Available to remove", selected = "Selected"
    case blocked = "Unavailable", failed = "Last attempt failed", running = "Running", protected = "Protected"
}

struct AppsPage: View {
    @ObservedObject var model: AppsModel
    let startup: StartupItemsModel
    let updates: AppUpdatesModel
    let native: NativeUpdatesModel
    let store: AppStoreModel
    @Binding var tab: AppsTab
    @State private var search = ""
    @State private var residualSearch = ""
    @State private var installedFilter: SoftwareResultFilter = .all
    @State private var residualFilter: SoftwareResultFilter = .all
    @AppStorage("apps.sort") private var sort = AppSort.size
    @State private var open: Set<String> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if tab == .startup { StartupItemsPage(model: startup, tab: $tab) }
            else if tab == .updates { AppUpdatesPage(model: updates, native: native, tab: $tab) }
            else if tab == .store { AppStorePage(model: store, tab: $tab) }
            else { uninstallBody }
        }
    }

    var uninstallBody: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, Theme.pagePadding).padding(.top, Theme.pageTop).padding(.bottom, Theme.Space.l)
            VStack(spacing: 8) {
                if model.exitRequested && model.working {
                    Text(tr("Wait for the app removal operation to finish before quitting."))
                        .font(Theme.body).foregroundStyle(Theme.caution).frame(maxWidth: .infinity, alignment: .leading)
                }
                if let notice = model.sizeNotice { NoticeBanner(text: notice) }
                if let outcome = model.outcome { NoticeBanner(text: outcome, dismiss: { model.outcome = nil }) }
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, model.sizeNotice != nil || model.outcome != nil ? 12 : 0)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if tab == .installed { installedList } else { leftoverList }
                }
                .padding(.horizontal, Theme.pagePadding).padding(.bottom, Theme.Space.xl)
            }
            footer
        }
        .onAppear { model.show(tab) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in runningAppsChanged() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in runningAppsChanged() }
        .onChange(of: tab) { t in
            if t != .installed { model.cancelAppReview() }
            if t != .leftovers { model.cancelOrphanReview() }
            model.show(t)
        }
        .sheet(item: Binding(get: { model.plan.map(PlanBox.init) }, set: { if $0 == nil { model.plan = nil } })) { box in
            let p = box.plan
            ConfirmSheet(title: p.removesApp ? tr("Uninstall %1$@?", p.app.name) : tr("Remove associated data for %1$@?", p.app.name),
                         summary: p.removesApp ? tr("%1$@ and %2$@ of its files go to the Trash: %3$@ in all.", p.app.name,
                                     String(max(0, p.paths.count - 1)), p.sizeText) : tr("Keep %1$@. Move only the selected associated files to the Trash: %2$@.", p.app.name, p.sizeText),
                         destructive: false, heading: tr("What will be moved to the Trash"),
                         lines: Self.lines(p),
                         retainedLines: Self.retainedLines(p), detailLines: Self.detailLines(p),
                         footnote: p.blocked ?? (p.removesApp ? tr("You can put them back from the Trash. Moves are listed in ~/Library/Logs/Thermo/clean.log.") : tr("Removing selected data can reset settings or sign-in state. Restore it from History before reopening the app.")),
                         confirmTitle: tr("Move to Trash"),
                         confirmEnabled: p.blocked == nil,
                         confirm: { model.uninstall(p) }, cancel: { model.plan = nil })
        }
        .sheet(item: $model.orphanReview) { review in
            let picked = review.items
            let ready = picked.filter { $0.blocked == nil }
            let kept = picked.filter { $0.blocked != nil }
            ConfirmSheet(title: tr("Remove data of %1$@ deleted apps?", String(ready.count)),
                         summary: tr("%1$@ goes to the Trash. Each one is checked again first: still not installed, not running, untouched for 30 days.",
                                     orphanSize(ready)),
                         destructive: false, heading: tr("What will be moved to the Trash"),
                         lines: ready.flatMap { o in o.items.map { $0.sizeText + "  " + FS.tilde($0.path) } },
                         retainedLines: kept.flatMap { o in [o.bundleID + ": " + (o.blocked ?? "")] + o.items.map { FS.tilde($0.path) } },
                         footnote: tr("You can put them back from the Trash. Moves are listed in ~/Library/Logs/Thermo/clean.log."),
                         confirmTitle: tr("Move to Trash"),
                         confirmEnabled: !ready.isEmpty && !model.working && !model.scanningOrphans,
                         confirm: { model.removeOrphans(picked) }, cancel: { model.orphanReview = nil })
        }
    }

    private func runningAppsChanged() { if tab == .installed { model.refreshRunning(settle: true) } }

    struct PlanBox: Identifiable { let plan: UninstallPlan; var id: String { plan.app.path } }

    static func lines(_ p: UninstallPlan) -> [String] {
        var out = p.removesApp ? [p.app.bundleSizeText + "  " + p.app.path] : []
        out += p.app.leftovers.filter { p.paths.contains($0.path) }.map { $0.sizeText + "  " + FS.tilde($0.path) }
        return out
    }

    static func retainedLines(_ p: UninstallPlan) -> [String] {
        var out = p.removesApp ? [] : [tr("App kept: %1$@", FS.tilde(p.app.path))]
        if let kept = p.ownershipKept, !kept.isEmpty {
            out.append(tr("Kept: shared data or ownership could not be established"))
            out += kept.map { FS.tilde($0) }
        }
        if let kept = p.kept, !kept.isEmpty {
            out.append(tr("Personal data kept"))
            out += kept.map { $0.sizeText + "  " + FS.tilde($0.path) }
        }
        if let kept = p.whitelisted, !kept.isEmpty {
            out.append(tr("Kept, whitelisted:"))
            out += kept.map { FS.tilde($0) }
        }
        return out
    }

    static func detailLines(_ p: UninstallPlan) -> [String] {
        var out: [String] = []
        if let issues = p.ownership?.issues, !issues.isEmpty {
            out.append(tr("Ownership could not be checked at:"))
            out += issues.map { FS.tilde($0) }
        }
        if p.kept?.isEmpty == false {
            out.append(p.removesApp ? tr("Kept, your data (profiles, chat history, mail); remove it in the app first, or with thermo apps uninstall --with-data:") : tr("Personal data kept. To include it while keeping the app, review thermo apps uninstall NAME --data-only --with-data --dry-run first."))
        }
        if p.removesApp, let cask = p.app.cask { out.append(tr("Homebrew installed it: run brew uninstall --cask %1$@ afterwards so Homebrew forgets it.", cask)) }
        if !p.receipts.isEmpty { out.append(tr("Installed by a package (%1$@); files it put outside your home folder stay.", p.receipts.joined(separator: ", "))) }
        return out
    }

    var header: some View {
        PageHeader(title: tr("Software"), subtitle: subtitle) {
            EmptyView()
        } below: {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                SoftwareTabPicker(tab: $tab)
                HStack(spacing: Theme.Space.s) {
                    if tab == .installed {
                        SearchField(text: $search, prompt: tr("Search names or paths"))
                        resultPicker($installedFilter, options: [.all, .available, .running, .protected])
                        Picker(tr("Sort"), selection: $sort) { ForEach(AppSort.allCases) { Text($0.title).tag($0) } }
                            .labelsHidden().fixedSize().controlSize(.small).help(tr("Sort apps"))
                    } else {
                        SearchField(text: $residualSearch, prompt: tr("Search app IDs or paths"))
                        resultPicker($residualFilter, options: [.all, .available, .selected, .blocked, .failed])
                    }
                }
            }
        }
    }

    private func resultPicker(_ choice: Binding<SoftwareResultFilter>, options: [SoftwareResultFilter]) -> some View {
        Picker(tr("Filter results"), selection: choice) {
            ForEach(options, id: \.self) { Text(tr($0.rawValue)).tag($0) }
        }.labelsHidden().fixedSize().controlSize(.small).accessibilityIdentifier("software-result-filter")
    }

    var subtitle: String {
        switch tab {
        case .installed:
            if model.apps.isEmpty && !model.measurementComplete { return tr("Looking…") }
            let base = tr("%1$@ apps · %2$@ with their files", String(model.apps.count), model.totalSizeText)
            return model.measuring ? base + " · " + tr("measuring %1$@ of %2$@", String(model.measured), String(model.apps.count)) : base
        case .leftovers:
            guard let o = model.orphans else { return tr("Looking for data of apps that are gone…") }
            if model.orphanScanComplete { return tr("%1$@ in %2$@ apps that are gone", orphanSize(o), String(o.count)) }
            // The warning below says the scan is incomplete; the subtitle says what was found anyway.
            return o.isEmpty ? tr("Data left behind by deleted apps") : tr("%1$@ in %2$@ apps that are gone", orphanSize(o), String(o.count)) + " · " + tr("so far")
        case .startup: return tr("Startup items")
        case .updates: return tr("Updates")
        case .store: return tr("Store")
        }
    }

    var filtered: [InstalledApp] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = model.apps.filter { app in
            guard q.isEmpty || [app.name, app.bundleID ?? "", app.path].contains(where: { $0.localizedCaseInsensitiveContains(q) }) else { return false }
            switch installedFilter {
            case .running: return model.running.contains(app.path)
            case .protected: return app.protected != nil
            case .available: return app.protected == nil && !model.running.contains(app.path)
            default: return true
            }
        }
        switch sort {
        case .size: return list.sorted { $0.totalBytes > $1.totalBytes }
        case .name: return list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .lastUsed:
            // Never-opened apps go last, which is where the ones worth removing usually are found.
            return list.sorted { (model.lastOpened[$0.path] ?? .distantPast) > (model.lastOpened[$1.path] ?? .distantPast) }
        }
    }

    func orphanSize(_ items: [OrphanData]) -> String {
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
        return AppSize.text(bytes, state: AppSize.combined(items.map(\.sizeState), bytes: bytes))
    }

    @ViewBuilder var installedList: some View {
        let list = filtered
        if list.isEmpty {
            if model.loading { SkeletonList(rows: 6) }
            else {
                EmptyState(symbol: "magnifyingglass", title: tr("No matching items"))
                if !search.isEmpty || installedFilter != .all {
                    Button(tr("Clear filters")) { search = ""; installedFilter = .all }.buttonStyle(PillButtonStyle())
                }
            }
        } else {
            RowList(items: list, inset: 62) { appCard($0) }
        }
    }

    /// `--expand-rows N` (offscreen snapshots only): open the first N apps so their details can be reviewed.
    func snapshotOpen(_ a: InstalledApp) -> Bool {
        let args = CommandLine.arguments
        guard args.contains("--offscreen"), let i = args.firstIndex(of: "--expand-rows"), i + 1 < args.count,
              let n = Int(args[i + 1]) else { return false }
        return filtered.prefix(n).contains { $0.path == a.path }
    }

    func appCard(_ a: InstalledApp) -> some View {
        let expanded = open.contains(a.path) || snapshotOpen(a)
        let running = model.running.contains(a.path)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: a.path)).resizable().frame(width: 36, height: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                        Text(a.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                            .lineLimit(1).layoutPriority(1).help(a.name)
                        if let v = a.version {
                            Text(v).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                    }
                    if a.protected != nil || running || a.cask != nil {
                        HStack(spacing: Theme.Space.xs) {
                            if a.protected != nil { StatusTag(text: tr("Protected")) }
                            if running { StatusTag(text: tr("Running"), color: Theme.caution) }
                            if a.cask != nil { StatusTag(text: "Homebrew") }
                        }
                    }
                    Text(a.protected ?? detail(a)).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                        .lineLimit(1).truncationMode(.middle).help(a.protected ?? detail(a))
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(a.totalSizeText).font(Theme.figure(.large)).foregroundStyle(Theme.textPrimary)
                        .contentTransition(.numericText())
                    if a.leftoverBytes > 0 {
                        Text(tr("%1$@ of files", AppSize.text(a.leftoverBytes, state: a.leftoverSizeState)))
                            .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                    }
                }
                Button(model.planning == a.path ? tr("Looking…") : tr("Uninstall…")) { model.review(a) }
                    .buttonStyle(PillButtonStyle()).controlSize(.small)
                    .disabled(a.protected != nil || running || model.working || model.planning != nil)
                    .help(a.protected ?? (running ? tr("%1$@ is running; quit it first", a.name) : tr("Lists every file first")))
                Button { toggle(a.path) } label: { DisclosureChevron(expanded: expanded) }
                    .buttonStyle(.plain).accessibilityLabel(tr("Details for %1$@", a.name))
                    .accessibilityValue(expanded ? tr("Expanded") : tr("Collapsed"))
            }
            .contentShape(Rectangle())
            .onTapGesture { toggle(a.path) }
            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    pathRow(a.path, a.bytes, state: a.bundleSizeState)
                    ForEach(a.leftovers, id: \.path) { pathRow($0.path, $0.bytes, state: $0.effectiveSizeState) }
                    if a.leftovers.isEmpty && a.relatedDataState == .complete {
                        Text(tr("No files of it found in your home folder.")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                    }
                    Button(tr("Review data only…")) { model.review(a, removeApp: false) }
                        .buttonStyle(PillButtonStyle()).controlSize(.small).padding(.top, 4)
                        .disabled(a.protected != nil || running || model.working || model.planning != nil)
                }
                .padding(.leading, 48)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .hoverHighlight()
        .animation(Theme.standard.unlessReduced(reduceMotion), value: expanded)
        .contextMenu {
            Button(tr("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: a.path)]) }
            if let id = a.bundleID {
                Button(tr("Copy ID")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(id, forType: .string) }
            }
        }
    }

    func detail(_ a: InstalledApp) -> String {
        let used = model.lastOpened[a.path].map { tr("opened %1$@", AgeFormat.string($0)) }
        return [used, a.bundleID, FS.tilde((a.path as NSString).deletingLastPathComponent)].compactMap { $0 }.joined(separator: " · ")
    }

    func toggle(_ id: String) { if open.contains(id) { open.remove(id) } else { open.insert(id) } }

    func pathRow(_ path: String, _ bytes: Int64, state: AppSizeState = .complete) -> some View {
        HStack {
            Text(FS.tilde(path)).font(Theme.mono).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
            Spacer()
            Text(AppSize.text(bytes, state: state)).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
        }
    }

    @ViewBuilder var leftoverList: some View {
        if let orphans = model.orphans {
            if !model.orphanScanComplete {
                InspectorPanel {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        Label(tr("Residual scan incomplete; showing known results"), systemImage: "exclamationmark.triangle")
                            .font(Theme.rowTitle).foregroundStyle(Theme.caution)
                        if model.orphanIssues.contains(where: { $0.message.contains("Full Disk Access") }) {
                            Button(tr("Open Full Disk Access")) { NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!) }
                                .buttonStyle(PillButtonStyle()).controlSize(.small)
                        }
                        if !model.orphanIssues.isEmpty {
                            DisclosureGroup {
                                VStack(alignment: .leading, spacing: Theme.Space.s) {
                                    ForEach(model.orphanIssues, id: \.self) { issue in
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(tr(issue.message)).font(Theme.secondary)
                                            if let path = issue.path {
                                                Text(FS.tilde(path)).font(Theme.mono)
                                                    .foregroundStyle(Theme.textTertiary).textSelection(.enabled)
                                            }
                                        }
                                        .textSelection(.enabled)
                                    }
                                }
                                .padding(.top, Theme.Space.s)
                            } label: {
                                Text(tr("Locations requiring another check")).font(Theme.secondary)
                            }
                            .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Space.m)
                }
            }
            let visible = visibleOrphans
            let pickable = visible.filter { $0.blocked == nil }
            if !visible.isEmpty {
            HStack(spacing: Theme.Space.xs) {
                SelectAllButton(title: tr("Visible results"), available: pickable.count,
                                selected: pickable.filter { model.selectedOrphans.contains($0.id) }.count,
                                selectAll: { model.selectedOrphans.formUnion(pickable.map(\.id)) },
                                clear: { model.selectedOrphans.subtract(pickable.map(\.id)) })
                    .disabled(model.working || model.scanningOrphans || model.reviewingOrphans)
                InfoButton(text: tr("Data of apps that are no longer installed: not running, untouched for 30 days, and Spotlight knows no app with that ID."))
                Spacer()
            }
            .padding(.horizontal, Theme.Space.xs)
            RowList(items: visible, inset: 54) { orphanCard($0) }
            } else if !orphans.isEmpty {
                EmptyState(symbol: "line.3.horizontal.decrease.circle", title: tr("No matching items"))
                Button(tr("Clear filters")) { residualSearch = ""; residualFilter = .all }.buttonStyle(PillButtonStyle())
            } else if model.orphanScanComplete {
                EmptyState(symbol: "checkmark.circle", title: tr("No data left behind by deleted apps."))
            } else if !model.scanningOrphans {
                // Without Full Disk Access a rescan reads the same places; point at the permission instead.
                let needsAccess = model.orphanIssues.contains { $0.message.contains("Full Disk Access") }
                EmptyState(symbol: "questionmark.folder", title: tr("Nothing found so far"),
                           detail: needsAccess ? tr("Protected places were skipped. Allow Full Disk Access above, then scan again.")
                               : tr("Some places could not be read. Scan again to check them."))
            }
        } else {
            SkeletonList(rows: 5)
        }
    }

    var visibleOrphans: [OrphanData] {
        let q = residualSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return (model.orphans ?? []).filter { item in
            guard q.isEmpty || item.bundleID.localizedCaseInsensitiveContains(q) ||
                    item.items.contains(where: { $0.path.localizedCaseInsensitiveContains(q) }) else { return false }
            switch residualFilter {
            case .selected: return item.blocked == nil && model.selectedOrphans.contains(item.id)
            case .blocked: return item.blocked != nil
            case .available: return item.blocked == nil
            case .failed: return model.orphanFailures[item.id]?.isEmpty == false
            default: return true
            }
        }
    }

    func orphanCard(_ o: OrphanData) -> some View {
        let ticked = model.selectedOrphans.contains(o.id)
        let expanded = open.contains(o.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                SelectToggle(selected: ticked, locked: o.blocked != nil, label: tr("Select %1$@", o.bundleID)) {
                    if ticked { model.selectedOrphans.remove(o.id) } else { model.selectedOrphans.insert(o.id) }
                }
                .disabled(model.working || model.scanningOrphans || model.reviewingOrphans)
                VStack(alignment: .leading, spacing: 2) {
                    Text(o.bundleID).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    if let failure = model.orphanFailures[o.id]?.sorted(by: { $0.key < $1.key }).first {
                        Label(tr("Last attempt: %1$@", failure.value), systemImage: "exclamationmark.circle")
                            .font(Theme.caption).foregroundStyle(Theme.caution).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(o.blocked ?? [trCount(o.items.count, "%1$@ place", "%1$@ places"), o.lastUsed.map { tr("last changed %1$@", AgeFormat.string($0)) }]
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(Theme.caption).foregroundStyle(o.blocked == nil ? Theme.textTertiary : Theme.caution)
                }
                Spacer()
                Text(o.sizeText).font(Theme.figure(.large)).foregroundStyle(Theme.textPrimary)
                Button { toggle(o.id) } label: { DisclosureChevron(expanded: expanded) }
                    .buttonStyle(.plain).accessibilityLabel(tr("Details for %1$@", o.bundleID))
                    .accessibilityValue(expanded ? tr("Expanded") : tr("Collapsed"))
            }
            .contentShape(Rectangle())
            .onTapGesture { toggle(o.id) }
            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(o.items, id: \.path) { file in
                        pathRow(file.path, file.bytes, state: file.effectiveSizeState)
                        if let failure = model.orphanFailures[o.id]?[file.path] {
                            Text(failure).font(Theme.caption).foregroundStyle(Theme.caution).textSelection(.enabled)
                        }
                    }
                }
                    .padding(.leading, 40)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(ticked ? Theme.accent.opacity(0.07) : .clear)
        .hoverHighlight()
        .animation(Theme.standard.unlessReduced(reduceMotion), value: expanded)
        .animation(Theme.quick.unlessReduced(reduceMotion), value: ticked)
    }

    var footer: some View {
        ActionBar {
            if tab == .installed {
                if model.measuring || model.working {
                    ProgressView().controlSize(.small)
                    Text(model.working ? tr("Moving to the Trash…") : tr("measuring %1$@ of %2$@", String(model.measured), String(model.apps.count)))
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary).monospacedDigit()
                } else {
                    Text(tr("Running apps, macOS apps, password managers, VPNs and input methods cannot be uninstalled here."))
                        .font(Theme.caption).foregroundStyle(Theme.textTertiary).lineLimit(2)
                }
                Spacer()
                if model.loading {
                    Button(tr("Stop")) { model.stopMeasuring() }.buttonStyle(PillButtonStyle())
                } else if model.apps.contains(where: { $0.totalSizeState != .complete }) {
                    Button(tr("Complete size measurement")) { model.load(exact: true) }.buttonStyle(PillButtonStyle()).disabled(model.working)
                }
                Button(tr("Scan again")) { model.load() }.buttonStyle(PillButtonStyle()).disabled(model.loading || model.working)
            } else {
                let selected = model.pickedOrphans
                let visibleIDs = Set(visibleOrphans.map(\.id))
                let hidden = selected.filter { !visibleIDs.contains($0.id) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(trCount(selected.count, "%1$@ item selected", "%1$@ items selected")).font(Theme.secondary)
                    if !hidden.isEmpty {
                        Text(tr("%1$@ selected outside this view", String(hidden.count))).font(Theme.caption).foregroundStyle(Theme.caution)
                    }
                }
                if model.scanningOrphans || model.working || model.reviewingOrphans { ProgressView().controlSize(.small) }
                Spacer()
                Button(tr("Scan again")) { model.scanOrphans() }.buttonStyle(PillButtonStyle()).disabled(model.scanningOrphans || model.working || model.reviewingOrphans)
                Button(model.reviewingOrphans ? tr("Reviewing selected residual data…") : selected.isEmpty ? tr("Review selection…") : tr("Review %1$@…", orphanSize(selected))) { model.reviewPickedOrphans() }
                    .buttonStyle(PillButtonStyle(prominent: true))
                    .disabled(model.pickedOrphans.isEmpty || model.working || model.scanningOrphans || model.reviewingOrphans)
            }
        }
    }
}

enum AppSort: String, CaseIterable, Identifiable {
    case size, name, lastUsed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .size: tr("Size")
        case .name: tr("Name")
        case .lastUsed: tr("Last opened")
        }
    }
}
