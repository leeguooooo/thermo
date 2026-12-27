import LocalAIUI
import ThermoUI
import NativeFeatureAPI
import AppKit
import Combine
import CleanKit
import SwiftUI
import ThermoL10n

enum SpaceTab: String, Hashable, CaseIterable {
    case browse, large, duplicates
}

struct ManualRemovalReview: Identifiable, Sendable {
    let id = UUID()
    let selection: [String: Int64]
    let measured: [String: Int64]
    let incomplete: Set<String>
    let identities: [String: String]
    let required: [String: String]
    /// Each picked duplicate and the copy it was compared with; its identity is in `required`.
    let keepers: [String: String]
    let sizeText: String
    let lines: [String]
    /// Soft-locked picks (git metadata) and what goes with each.
    var cautions: [String] = []
}

/// The space browser: the home folder measured once, then any folder looked into without walking
/// again; the big files; the duplicate files. What the user picks waits in one basket and goes to
/// the Trash only after a confirmation that lists every path.
@MainActor
final class SpaceLensModel: ObservableObject {
    let work=FeatureTasks()
    private let services:any SpaceServices
    var canStopFeature: Bool { !working && !work.hasOperations }

    /// Where measuring starts: the whole disk, so the folders add up to what the disk uses.
    let root: String
    /// Whose files may be moved to the Trash; never the scan root, which can be "/".
    let home: String
    @Published private(set) var tree: SpaceTree? { didSet { treeRevision &+= 1; shownRefusals = [:]; shownWhitelist = nil } }
    private var treeRevision = 0
    /// Files went outside this page that the tree cannot subtract; the sizes are too high until measured again.
    @Published private(set) var outdated = false
    /// A large saved tree is read in the background; until then there is nothing to show and no reason to measure.
    @Published private(set) var loadingSaved = false
    private var wantsTree = false, savingTree = false
    private var removalNotices: AnyCancellable?
    private var pendingRemovals = Set<String>(), applyingRemovals = false
    @Published var path: String
    @Published private(set) var scanning = false
    @Published private(set) var stopping = false
    @Published private(set) var progress: SpaceLens.Progress?
    /// Picked paths and what removing each gives back.
    @Published var basket: [String: Int64] = [:]
    @Published private(set) var working = false
    @Published var exitRequested = false
    @Published var outcome: String?
    @Published private(set) var outcomeIsWarning = false
    /// When Spotlight last saw each big file opened (nil inside: it does not know).
    @Published private(set) var lastOpened: [String: Date?] = [:]
    @Published private(set) var duplicates: [DuplicateGroup]?
    @Published private(set) var duplicateReport: DuplicateScanReport?
    @Published private(set) var duplicateStopped = false
    @Published private(set) var findingDuplicates = false
    @Published private(set) var stoppingDuplicates = false
    @Published private(set) var duplicateProgress: Duplicates.Progress?
    private var visibility = SamplingLeases()
    private var cancellation: ScanCancellation?
    /// Trashed while a measurement runs; its tree still holds them.
    private var removedDuringScan = Set<String>()
    private var scanGeneration = UUID(), needsRestoreRefresh = false, pendingRestoreRefresh = false
    private var lastOpenedGeneration = UUID()
    @Published private(set) var loadingLastOpened = false
    private var lastOpenedCancellation: ScanCancellation?
    private var wantsLastOpened = false
    private let readLastOpened: @Sendable (String) -> Date?
    private var duplicateCancellation: ScanCancellation?
    private var duplicateInFlight = false, pendingDuplicate = false
    private let searchDuplicates: @Sendable ([String], ScanCancellation, ((Duplicates.Progress) -> Void)?) -> DuplicateScanReport
    private let cache: URL
    private let measure: @Sendable (String, ScanCancellation, ((SpaceLens.Progress) -> Void)?) -> SpaceTree
    private var selectionIdentities: [String: String] = [:]
    private var selectionSizeStates: [String: AppSizeState] = [:]
    private var selectionRequirements: [String: [String: String]] = [:]
    typealias Removal = @Sendable ([String], [String: Int64], String, Set<String>, [String: String], [String: String]) -> CleanResult
    /// Tests put their own removal here; nil runs `ManualRemoval.trash`.
    private let remove: Removal?
    /// Same contract as `remove`, but deletes for good instead of moving to the Trash.
    private let delete: Removal?

    init(services:any SpaceServices,enabled: @escaping () -> Bool = {true}, root: String = "/", home: String? = nil, cache: URL = SpaceLens.cacheURL,
         backgroundCacheBytes: Int64 = 2 << 20,
         measure: @escaping @Sendable (String, ScanCancellation, ((SpaceLens.Progress) -> Void)?) -> SpaceTree = { SpaceLens.scan($0, cancellation: $1, progress: $2) },
         remove: Removal? = nil, delete: Removal? = nil,
         searchDuplicates: @escaping @Sendable ([String], ScanCancellation, ((Duplicates.Progress) -> Void)?) -> DuplicateScanReport = {
             Duplicates.scan(in: $0, cancellation: $1, progress: $2)
         }, readLastOpened: @escaping @Sendable (String) -> Date? = { SpaceLens.lastOpened($0) }) {
        self.services=services
        self.readLastOpened = readLastOpened
        self.root = root; self.home = home ?? (root == "/" ? NSHomeDirectory() : root)
        self.cache = cache; self.measure = measure; self.remove = remove; self.delete = delete
        self.searchDuplicates = searchDuplicates
        path = root
        work.enabled=enabled
        removalNotices = NotificationCenter.default.publisher(for: SpaceLens.itemsRemoved).receive(on: DispatchQueue.main).sink { [weak self] note in
            guard let removal = note.object as? SpaceLens.Removal else { return }
            MainActor.assumeIsolated { self?.removedElsewhere(removal) }
        }
        guard enabled() else { return }
        var saved = stat()
        if lstat(cache.path, &saved) == 0, saved.st_size > backgroundCacheBytes { loadSavedTree() }
        else { tree = SpaceLens.cached(root: root, from: cache) }
    }

    private func loadSavedTree() {
        loadingSaved = true
        let generation = scanGeneration, root = root, cache = cache
        work.run(priority: .userInitiated, onSkipped: { self.loadingSaved = false }) {
            let saved = SpaceLens.cached(root: root, from: cache), outmoded = saved != nil && SpaceLens.cacheIsOutmoded(at: cache)
            await MainActor.run {
                self.loadingSaved = false
                guard self.tree == nil else { return }
                if self.scanGeneration == generation, let saved {
                    self.tree = saved
                    self.path = Self.nearestFolder(self.path, in: saved)
                    self.applyRemovals()
                    if outmoded { self.saveTree() }
                    if self.wantsLastOpened { self.loadLastOpened() }
                } else if self.wantsTree, !self.scanning { self.scan() }
            }
        }
    }

    /// Encoding a whole disk takes a while, so one writer runs off the main thread. A tree that changed
    /// meanwhile replaces what was written; one that is gone or out of date leaves nothing behind.
    private func saveTree() {
        guard let tree, !outdated, !savingTree else { return }
        savingTree = true
        let revision = treeRevision, cache = cache
        work.run(priority: .utility, onSkipped: { self.savingTree = false }) {
            SpaceLens.save(tree, to: cache)
            await MainActor.run {
                self.savingTree = false
                guard self.treeRevision != revision || self.outdated else { return }
                SpaceLens.invalidateCache(at: cache)
                self.saveTree()
            }
        }
    }

    /// Cleanup or an uninstall removed files while this model holds a tree.
    func removedElsewhere(_ removal: SpaceLens.Removal) {
        guard work.acceptsWork else { return }
        let removed = Set(removal.paths.filter { $0 == root || $0.hasPrefix(root == "/" ? "/" : root + "/") })
        guard !removed.isEmpty || !removal.exact else { return }
        forget(removed)
        if scanning { removedDuringScan.formUnion(removed) }
        if !removal.exact { markOutdated() }
        pendingRemovals.formUnion(removed)
        applyRemovals()
    }

    private func markOutdated() {
        guard tree != nil || scanning || loadingSaved else { return }
        outdated = true
        SpaceLens.invalidateCache(at: cache)
    }

    /// Cleanup reports many paths in a row; they are taken out of the tree together, off the main thread.
    private func applyRemovals() {
        guard !applyingRemovals, !loadingSaved, !pendingRemovals.isEmpty else { return }
        let paths = pendingRemovals
        pendingRemovals = []
        guard let before = tree else { return }
        applyingRemovals = true
        let revision = treeRevision
        work.run(priority: .userInitiated, onSkipped: { self.applyingRemovals = false }) {
            let after = before.afterRemovalElsewhere(paths)
            await MainActor.run {
                self.applyingRemovals = false
                if self.treeRevision == revision {
                    self.tree = after.tree
                    if after.tree.folder(self.path) == nil { self.path = Self.nearestFolder(self.path, in: after.tree) }
                    // A running measurement counts these files itself.
                    if !after.exact, !self.scanning { self.markOutdated() }
                    self.saveTree()
                } else if self.tree?.scanned == before.scanned { self.pendingRemovals.formUnion(paths) }
                self.applyRemovals()
            }
        }
    }

    /// Drops what the page still remembers about paths that are gone.
    private func forget(_ removed: Set<String>) {
        guard !removed.isEmpty else { return }
        lastOpened = lastOpened.filter { !SpaceLens.isInside($0.key, removed) }
        for path in basket.keys where SpaceLens.isInside(path, removed) {
            basket[path] = nil; selectionIdentities[path] = nil; selectionRequirements[path] = nil; selectionSizeStates[path] = nil
        }
        if let groups = duplicates {
            duplicates = groups.compactMap { g in
                var g = g
                g.paths.removeAll { SpaceLens.isInside($0, removed) }
                guard g.paths.count > 1 else { return nil }
                g.reclaimable = g.paths.dropFirst().reduce(0) { $0 + (g.privateBytes?[$1] ?? 0) }
                g.reclaimableState = g.paths.dropFirst().allSatisfy { g.privateBytes?[$0] != nil } ? .complete : (g.reclaimable > 0 ? .incomplete : .unavailable)
                return g
            }
        }
        duplicateReport?.groups = duplicates ?? []
    }

    var folder: SpaceFolder? { tree?.folder(path) }
    var basketBytes: Int64 { basket.filter { sizeState($0.key) != .unavailable && sizeState($0.key) != .unmeasured }.values.reduce(0, +) }
    func sizeState(_ path: String) -> AppSizeState {
        if let state = selectionSizeStates[path] { return state }
        if let entry = tree?.folder(path)?.entry { return entry.effectiveSizeState }
        if let entry = tree?.folder((path as NSString).deletingLastPathComponent)?.children.first(where: { $0.path == path }) { return entry.effectiveSizeState }
        if tree?.large.contains(where: { $0.path == path }) == true { return .complete }
        if duplicates?.contains(where: { $0.privateBytes?[path] != nil }) == true { return .complete }
        return .unavailable
    }
    var basketSizeText: String { AppSize.text(basketBytes, state: AppSize.combined(basket.keys.map(sizeState), bytes: basketBytes)) }

    static let duplicateRoots = ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"]
        .map { NSHomeDirectory() + "/" + $0 }

    /// Each tab is a new page, and the old one disappears after the new one appeared: only the last to go stops the readers.
    func setVisible(_ active: Bool, owner: UUID) {
        visibility.set(owner, active: active)
        if !visibility.active { wantsTree = false; stopLastOpened(); stopDuplicates() }
    }

    func retireVisibility() { visibility = SamplingLeases(); wantsTree = false; stop(); stopDuplicates() }

    func show(_ tab: SpaceTab) {
        guard work.acceptsWork else { return }
        shownRefusals = [:]; shownWhitelist = nil
        wantsTree = tab != .duplicates
        if tab != .duplicates {
            stopDuplicates()
            if tree == nil, !loadingSaved { scan() }
        }
        if tab == .large { loadLastOpened() } else { stopLastOpened() }
    }

    func scan() {
        guard work.acceptsWork else {return}
        guard !working else { return }
        if scanning {
            if needsRestoreRefresh { pendingRestoreRefresh = true }
            return
        }
        cancellation?.cancel()
        lastOpenedGeneration = UUID(); lastOpenedCancellation?.cancel(); lastOpened = [:]
        let token = ScanCancellation()
        cancellation = token
        scanGeneration = UUID(); let generation = scanGeneration
        needsRestoreRefresh = false; pendingRestoreRefresh = false
        scanning = true
        stopping = false
        progress = nil
        outdated = false
        removedDuringScan = []
        let root = root
        let measure = self.measure, cache = self.cache
        work.run(priority: .userInitiated) {
            let tree = measure(root, token) { p in
                Task { @MainActor in if self.cancellation === token && self.scanGeneration == generation && !token.isCancelled { self.progress = p } }
            }
            if !token.isCancelled { SpaceLens.save(tree, to: cache) }
            if token.isCancelled { SpaceLens.invalidateCache(at: cache) }
            await MainActor.run {
                guard self.cancellation === token else { return }
                self.scanning = false
                self.stopping = false
                self.progress = nil
                self.cancellation = nil
                if self.pendingRestoreRefresh { self.pendingRestoreRefresh = false; self.scan(); return }
                guard self.scanGeneration == generation else { return }
                let late = self.removedDuringScan.filter(tree.mayCount)
                self.tree = late.isEmpty ? tree : tree.removing(late)
                self.removedDuringScan = []
                self.pendingRemovals = []
                if self.outdated { SpaceLens.invalidateCache(at: cache) }
                else if !late.isEmpty, !token.isCancelled { self.saveTree() }
                if let tree = self.tree { self.path = Self.nearestFolder(self.path, in: tree) }
                self.lastOpened = [:]
                if self.wantsLastOpened { self.loadLastOpened() }
            }
        }
    }

    func stop() {
        stopLastOpened()
        pendingRestoreRefresh = false
        guard scanning else { return }
        cancellation?.cancel()
        stopping = true
    }

    func stopFeature() {
        work.stop();scanGeneration=UUID();stop();stopDuplicates()
        lastOpenedGeneration=UUID();pendingRestoreRefresh=false
    }
    func finishFeatureStop() async {
        await work.finish()
        tree=nil;progress=nil;basket=[:];lastOpened=[:];duplicates=nil;duplicateReport=nil
        selectionIdentities=[:];selectionSizeStates=[:];selectionRequirements=[:];removedDuringScan=[]
        scanning=false;stopping=false;findingDuplicates=false;stoppingDuplicates=false;loadingLastOpened=false
        duplicateProgress=nil;outcome=nil;outcomeIsWarning=false;path=root
        outdated=false;loadingSaved=false;wantsTree=false;savingTree=false;applyingRemovals=false;pendingRemovals=[]
    }

    func invalidateAfterRestore(_ paths: [String]) {
        guard paths.contains(where: { $0 == root || $0.hasPrefix(root == "/" ? "/" : root + "/") }) else { return }
        scanGeneration = UUID(); needsRestoreRefresh = true; pendingRestoreRefresh = false
        cancellation?.cancel(); progress = nil
        if scanning { stopping = true }
        stopDuplicates(); duplicates = nil; duplicateReport = nil; duplicateStopped = false
        stopLastOpened(); lastOpenedGeneration = UUID(); lastOpened = [:]
        basket = [:]; selectionIdentities = [:]; selectionRequirements = [:]; selectionSizeStates = [:]
        tree = nil; outcome = nil; outcomeIsWarning = false
        outdated = false; wantsTree = false; pendingRemovals = []
        if !SpaceLens.invalidateCache(at: cache) { outcomeIsWarning = true; outcome = tr("The old space cache could not be cleared; scan again before using saved results") }
    }

    func open(_ path: String) { guard work.acceptsWork else{return};if tree?.folder(path) != nil { self.path = path } }

    /// Show `path` in the folder browser, from another page: the folder itself, or the nearest folder
    /// holding it. Before the first measurement the path waits for the tree.
    func reveal(_ path: String) {
        guard work.acceptsWork else {return}
        guard let tree else { self.path = path; return }
        self.path = Self.nearestFolder(path, in: tree)
    }

    nonisolated static func nearestFolder(_ path: String, in tree: SpaceTree) -> String {
        var p = path
        while tree.folder(p) == nil, tree.covers(p), p != tree.root, p != "/" { p = (p as NSString).deletingLastPathComponent }
        return tree.folder(p) != nil ? p : tree.root
    }

    /// `whitelist`: already read for this pass over many paths; nil reads it now.
    func refusal(_ path: String, whitelist: Whitelist? = nil) -> String? {
        guard work.acceptsWork else{return tr("This feature is switched off.")}
        if SpaceLens.isVirtual(path) { return tr("Not a folder: this space is a separate volume or could not be read") }
        return ManualRemoval.refusal(path, home: home, whitelist: whitelist, allowGitMetadata: true)
    }

    /// What a row says, kept until the tree changes or the page is shown again, so drawing a long list does
    /// not read the whitelist for every file. Picking and removing check the path again.
    func shownRefusal(_ path: String) -> String? {
        guard work.acceptsWork else { return refusal(path) }
        if let known = shownRefusals[path] { return known }
        if shownWhitelist == nil { shownWhitelist = passWhitelist() }
        let why = refusal(path, whitelist: shownWhitelist)
        shownRefusals[path] = .some(why)
        return why
    }
    private var shownRefusals: [String: String?] = [:]
    private var shownWhitelist: Whitelist?
    /// Nil when it cannot be read: each path is then refused with the reason.
    private func passWhitelist() -> Whitelist? { try? Whitelist.loadForRemoval(home: home) }

    func toggle(_ path: String, bytes: Int64, whitelist: Whitelist? = nil) {
        guard work.acceptsWork else {return}
        guard !working else { return }
        if basket[path] != nil { basket[path] = nil; selectionIdentities[path] = nil; selectionRequirements[path] = nil; selectionSizeStates[path] = nil; return }
        guard refusal(path, whitelist: whitelist) == nil else { return }
        guard let identity = ManualRemoval.reviewIdentity(path) else { outcomeIsWarning = true; outcome = tr("Could not verify the selected item; refresh before selecting it"); return }
        // A folder already holds what is under it; picking one replaces its picked insides,
        // and an inside path is not picked again on top of its picked folder.
        if basket.keys.contains(where: { path.hasPrefix($0 + "/") }) { return }
        for key in basket.keys where key.hasPrefix(path + "/") { basket[key] = nil; selectionIdentities[key] = nil; selectionRequirements[key] = nil; selectionSizeStates[key] = nil }
        selectionSizeStates[path] = sizeState(path)
        basket[path] = bytes
        selectionIdentities[path] = identity
    }

    func isCovered(_ path: String) -> Bool { basket.keys.contains { path.hasPrefix($0 + "/") } }

    /// One line per path for the confirmation, biggest first.
    var basketLines: [String] {
        basket.sorted { $0.value > $1.value }.map { AppSize.text($0.value, state: sizeState($0.key)) + "  " + FS.tilde($0.key) }
    }

    func removalReview() -> ManualRemovalReview? {
        guard work.acceptsWork else{return nil}
        guard !working, !stopping, !basket.isEmpty else { return nil }
        return ManualRemovalReview(selection: basket,
            measured: basket.filter { sizeState($0.key) != .unavailable && sizeState($0.key) != .unmeasured },
            incomplete: Set(basket.keys.filter { sizeState($0) != .complete }), identities: selectionIdentities,
            required: basket.keys.reduce(into: [String: String]()) { result, path in
                result.merge(selectionRequirements[path] ?? [:]) { first, _ in first }
            }, keepers: selectionRequirements.compactMapValues { $0.keys.first }.filter { basket[$0.key] != nil },
            sizeText: basketSizeText, lines: basketLines,
            cautions: basket.keys.sorted().compactMap { p in ManualRemoval.caution(p).map { FS.tilde(p) + "  " + $0 } })
    }

    func trash(review: ManualRemovalReview? = nil, permanent: Bool = false) {
        guard work.acceptsWork else {return}
        guard !working else { return }
        guard let current = removalReview() else {
            if review != nil { outcomeIsWarning = true; outcome = tr("Selection changed after review; review the items again.") }
            return
        }
        let frozen = review ?? current
        guard frozen.selection == current.selection, frozen.measured == current.measured,
              frozen.incomplete == current.incomplete, frozen.identities == current.identities, frozen.required == current.required,
              frozen.keepers == current.keepers else {
            outcomeIsWarning = true; outcome = tr("Selection changed after review; review the items again."); return
        }
        let picked = frozen.selection, measured = frozen.measured, incomplete = frozen.incomplete
        let identities = frozen.identities, required = frozen.required, keepers = frozen.keepers, home = home
        let injected = permanent ? self.delete : self.remove
        stopDuplicates()
        working = true; exitRequested = false
        let lease = services.protectRemoval { self.exitRequested = true }
        work.run(priority: .userInitiated,onSkipped:{ [self] in
            working=false;exitRequested=false
            lease.finish()
        }) {
            let result = injected?(picked.keys.sorted(), measured, home, incomplete, identities, required)
                ?? ManualRemoval.trash(picked.keys.sorted(), sizes: measured, home: home, incompletePaths: incomplete, reviewIdentities: identities,
                                       requiredIdentities: required, keepers: keepers, permanent: permanent, allowGitMetadata: true)
            await MainActor.run { self.afterTrash(result); lease.finish() }
        }
    }

    func afterTrash(_ result: CleanResult) {
        working = false
        let removed = Set(result.removed)
        if scanning { removedDuringScan.formUnion(removed) }
        if !removed.isEmpty {
            lastOpenedGeneration = UUID(); lastOpenedCancellation?.cancel()
        }
        let cacheCleared = removed.isEmpty || SpaceLens.invalidateCache(at: cache)
        forget(removed)
        if let t = tree {
            let updated = t.removing(removed)
            tree = updated
            saveTree()
            if updated.folder(path) == nil { path = root }
        }
        var parts = ManualRemoval.feedback(result)
        outcomeIsWarning = !result.failed.isEmpty || !cacheCleared
        if !cacheCleared { parts.append(tr("The old space cache could not be cleared; scan again before using saved results")) }
        outcome = parts.joined(separator: " ")
        if wantsLastOpened { loadLastOpened() }
    }

    /// Keep one physical metadata reader until it returns, including after cancellation.
    func loadLastOpened() {
        guard work.acceptsWork else {return}
        wantsLastOpened = true
        guard !loadingLastOpened, !scanning, !working else { return }
        let files = (tree?.large ?? []).prefix(3000).map(\.path).filter { lastOpened[$0] == nil }
        guard !files.isEmpty else { return }
        let generation = lastOpenedGeneration, token = ScanCancellation(), read = readLastOpened
        lastOpenedCancellation = token; loadingLastOpened = true
        work.run(priority: .utility) {
            var found: [String: Date?] = [:]
            for file in files {
                if token.isCancelled { break }
                let value = read(file)
                if token.isCancelled { break }
                found[file] = .some(value)
            }
            let result = found
            await MainActor.run {
                self.loadingLastOpened = false; self.lastOpenedCancellation = nil
                if self.wantsLastOpened && !token.isCancelled && self.lastOpenedGeneration == generation {
                    self.lastOpened.merge(result) { _, new in new }
                }
                if self.wantsLastOpened { self.loadLastOpened() }
            }
        }
    }

    func stopLastOpened() {
        wantsLastOpened = false
        lastOpenedCancellation?.cancel()
    }

    var duplicateSizeText: String {
        duplicateSizeText(in: duplicates ?? [])
    }
    func duplicateSizeText(in groups: [DuplicateGroup]) -> String {
        let bytes = groups.reduce(Int64(0)) { $0 + $1.reclaimable }
        let states = groups.map { $0.reclaimableState ?? .unavailable } +
            (duplicateReport?.complete == true && !duplicateStopped ? [] : [.incomplete])
        return AppSize.text(bytes, state: AppSize.combined(states, bytes: bytes))
    }

    func findDuplicates() {
        guard work.acceptsWork else {return}
        guard !working else { return }
        if duplicateInFlight {
            pendingDuplicate = true; duplicateCancellation?.cancel(); stoppingDuplicates = true
            return
        }
        clearDuplicateSelectionsForNewScan()
        duplicateInFlight = true
        duplicateStopped = false
        let token = ScanCancellation()
        duplicateCancellation = token
        findingDuplicates = true
        stoppingDuplicates = false
        duplicateProgress = nil
        let roots = Duplicates.defaultRoots(home: home)
        let search = searchDuplicates
        work.run(priority: .userInitiated) {
            let report = search(roots, token) { p in
                Task { @MainActor in if self.duplicateCancellation === token && !token.isCancelled { self.duplicateProgress = p } }
            }
            await MainActor.run {
                self.duplicateInFlight = false
                self.duplicateCancellation = nil
                let pending = self.pendingDuplicate; self.pendingDuplicate = false
                self.findingDuplicates = false
                self.stoppingDuplicates = false
                self.duplicateProgress = nil
                if pending { self.findDuplicates(); return }
                if !token.isCancelled { self.duplicateReport = report; self.duplicates = report.groups }
            }
        }
    }

    func stopDuplicates() {
        if duplicateInFlight { duplicateStopped = true }
        duplicateCancellation?.cancel()
        pendingDuplicate = false
        stoppingDuplicates = duplicateInFlight
        duplicateProgress = nil
    }

    private func clearDuplicateSelectionsForNewScan() {
        let selected = Array(selectionRequirements.keys)
        for path in selected {
            basket[path] = nil; selectionIdentities[path] = nil
            selectionRequirements[path] = nil; selectionSizeStates[path] = nil
        }
        if !selected.isEmpty {
            outcomeIsWarning = false
            outcome = tr("%1$@ previous duplicate selections cleared; choose files from the new comparison.", String(selected.count))
        }
    }

    private struct DuplicateChoice {
        let path: String, identity: String, keeper: String, keeperIdentity: String
        let bytes: Int64?
    }

    private func duplicateChoices(in groups: [DuplicateGroup], only path: String? = nil) -> [DuplicateChoice]? {
        guard !findingDuplicates else {
            outcomeIsWarning = true
            outcome = tr("Wait for the duplicate scan to finish before choosing files.")
            return nil
        }
        func changed() {
            outcomeIsWarning = true; outcome = tr("Duplicate comparison changed; compare the files again")
        }
        let currentGroups = Set(duplicates ?? [])
        var choices: [DuplicateChoice] = []
        let whitelist = passWhitelist()
        for group in groups {
            guard currentGroups.contains(group), group.paths.count > 1,
                  let keeper = group.paths.first, let identities = group.reviewIdentities,
                  let retained = identities[keeper] else { changed(); return nil }
            let candidates = path.map { [$0] } ?? Array(group.paths.dropFirst())
            guard candidates.allSatisfy({ $0 != keeper && group.paths.contains($0) }) else { changed(); return nil }
            guard basket[keeper] == nil, !isCovered(keeper), !candidates.contains(where: isCovered) else {
                outcomeIsWarning = true
                outcome = tr("A copy to keep or a containing folder is already selected. Deselect overlapping items before choosing duplicates.")
                return nil
            }
            guard ManualRemoval.reviewIdentity(keeper) == retained else { changed(); return nil }
            for candidate in candidates where refusal(candidate, whitelist: whitelist) == nil {
                guard let identity = identities[candidate], ManualRemoval.reviewIdentity(candidate) == identity else { changed(); return nil }
                choices.append(DuplicateChoice(path: candidate, identity: identity, keeper: keeper,
                                               keeperIdentity: retained, bytes: group.privateBytes?[candidate]))
            }
        }
        return choices
    }

    private func applyDuplicateChoices(_ choices: [DuplicateChoice]) {
        if !choices.isEmpty { outcome = nil; outcomeIsWarning = false }
        for choice in choices {
            basket[choice.path] = choice.bytes ?? 0
            selectionIdentities[choice.path] = choice.identity
            selectionRequirements[choice.path] = [choice.keeper: choice.keeperIdentity]
            selectionSizeStates[choice.path] = choice.bytes == nil ? .unavailable : .complete
        }
    }

    /// Review every choice first, including files already selected on another page.
    func pickAllButOldest() {
        pickAllButOldest(in: duplicates ?? [])
    }

    func pickAllButOldest(in groups: [DuplicateGroup]) {
        guard work.acceptsWork, !working, let choices = duplicateChoices(in: groups) else { return }
        applyDuplicateChoices(choices)
    }

    func toggleDuplicate(_ path: String, group: DuplicateGroup) {
        guard work.acceptsWork else {return}
        guard !working else { return }
        if basket[path] != nil { toggle(path, bytes: 0); return }
        guard let choices = duplicateChoices(in: [group], only: path) else { return }
        applyDuplicateChoices(choices)
    }

    func clearBasket() { guard work.acceptsWork else{return};guard !working else { return }; basket = [:]; selectionIdentities = [:]; selectionRequirements = [:]; selectionSizeStates = [:] }

    /// Whether `path` can be ticked by a select-all: not refused, not inside a picked folder.
    func pickable(_ path: String) -> Bool { work.acceptsWork && shownRefusal(path) == nil && !isCovered(path) }

    /// Adds what the user accepted from an AI review; never removes a pick, never overrides a lock.
    func pick(_ chosen: [String: Int64]) {
        guard work.acceptsWork else {return}
        let whitelist = passWhitelist()
        for (path, bytes) in chosen.sorted(by: { $0.key.count < $1.key.count }) where basket[path] == nil {
            toggle(path, bytes: bytes, whitelist: whitelist)
        }
    }

    /// Picks every listed path that is not picked yet, each through the same checks as one tick.
    func pick(_ files: [(path: String, bytes: Int64)]) {
        guard work.acceptsWork else {return}
        guard !working else { return }
        let whitelist = passWhitelist()
        for file in files where basket[file.path] == nil { toggle(file.path, bytes: file.bytes, whitelist: whitelist) }
    }

    /// Unpicks every listed path that is picked.
    func unpick(_ paths: [String]) {
        guard work.acceptsWork else {return}
        guard !working else { return }
        for path in paths where basket[path] != nil { toggle(path, bytes: 0) }
    }

    /// Picks every copy but the kept one in `group`, with the same review as "Keep the oldest of each".
    func pickAllButOldest(in group: DuplicateGroup) {
        pickAllButOldest(in: [group])
    }
}

struct SpacePage: View {
    @ObservedObject var model: SpaceLensModel
    @Binding var tab: SpaceTab
    @State private var owner = UUID()
    @State private var confirming: ManualRemovalReview?
    @State private var olderThan = 0
    @State private var duplicateQuery = ""
    @State private var selectedGroupsOnly = false
    @State private var asking: LocalAIQuestion?
    @State private var tidying: LocalAIFolderQuestion?
    @ObservedObject private var ai = LocalAIStore.shared

    var body: some View {
        VStack(spacing: 0) {
            header.pageColumn().padding(.top, Theme.pageTop).padding(.bottom, Theme.Space.l)
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if model.exitRequested && model.working {
                    Text(tr("Wait for the selected files to finish moving before quitting.")).font(Theme.body).foregroundStyle(Theme.caution)
                }
                if let outcome = model.outcome {
                    NoticeBanner(text: outcome, dismiss: { model.outcome = nil })
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pageColumn()
            .padding(.bottom, model.outcome != nil || (model.exitRequested && model.working) ? Theme.Space.m : 0)
            switch tab {
            case .browse: browse
            case .large: largeList
            case .duplicates: duplicateList
            }
            footer
        }
        .onAppear { model.setVisible(true, owner: owner); model.show(tab) }
        .onChange(of: tab) { model.show($0) }
        .onDisappear { model.setVisible(false, owner: owner) }
        .sheet(item: $asking) { q in AskAISheet(question: q, scope:model.work) { asking = nil } }
        .sheet(item: $tidying) { q in AIFolderReviewSheet(question: q, model: model) { tidying = nil } }
        .onAppear { ai.discover() }
        .sheet(item: $confirming) { review in
            ManualRemovalSheet(review: review,
                               confirm: { permanent in confirming = nil; model.trash(review: review, permanent: permanent) },
                               cancel: { confirming = nil })
        }
    }

    // MARK: Header and footer

    var header: some View {
        PageHeader(title: tr("Space Lens"), subtitle: subtitle) {
            if tab != .duplicates, model.outdated, !model.scanning {
                Label(tr("Sizes may be out of date"), systemImage: "clock.arrow.circlepath").font(Theme.caption).foregroundStyle(Theme.caution)
                InfoButton(text: tr("Files were removed outside Space Lens. Measure again to update the sizes."))
            } else if tab != .duplicates, let tree = model.tree, !tree.complete {
                Label(tr("Scan incomplete"), systemImage: "exclamationmark.triangle").font(Theme.caption).foregroundStyle(Theme.caution)
                InfoButton(text: tr("Some locations were not fully measured. Sizes and chart areas show only known data."))
            }
        } below: {
            ThermoTabs(selection: $tab, options: [(.browse, tr("Folders")), (.large, tr("Large files")), (.duplicates, tr("Duplicates"))],
                       size: .navigation, label: tr("Show"))
        }
    }

    var subtitle: String? {
        if tab == .duplicates && !model.scanning { return nil }
        if model.stopping { return tr("Stopping…") }
        if model.scanning {
            guard let p = model.progress else { return model.root == "/" ? tr("Measuring the whole disk…") : tr("Measuring your home folder…") }
            return tr("Measuring… %1$@ files, %2$@", p.files.formatted(), ByteFormat.string(p.bytes))
        }
        if model.loadingSaved { return tr("Loading saved results…") }
        guard let t = model.tree, let top = t.folder(t.root) else { return tr("Size unavailable") }
        return t.root == "/" ? tr("Whole disk %1$@ · measured %2$@", top.entry.sizeText, AgeFormat.string(t.scanned))
            : tr("Home folder %1$@ · measured %2$@", top.entry.sizeText, AgeFormat.string(t.scanned))
    }

    var footer: some View {
        ActionBar {
            if model.scanning || model.working {
                ProgressView().controlSize(.small)
                if model.scanning {
                    Button(tr("Stop measuring")) { model.stop() }.buttonStyle(PillButtonStyle()).disabled(model.stopping)
                }
            } else if tab != .duplicates {
                Button(tr("Measure again")) { model.scan() }.buttonStyle(PillButtonStyle()).disabled(model.working)
            }
            if !model.basket.isEmpty {
                Button(tr("Clear")) { model.clearBasket() }.buttonStyle(PillButtonStyle()).disabled(model.working)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(model.basket.isEmpty ? tr("Tick files or folders to remove them") : trCount(model.basket.count, "%1$@ picked", "%1$@ picked"))
                    .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                if tab == .duplicates, !model.basket.isEmpty {
                    let visible = Set(visibleDuplicateGroups.flatMap(\.paths))
                    let hidden = Set(model.basket.keys).subtracting(visible).count
                    if hidden > 0 { Text(tr("%1$@ selected outside this view", String(hidden))).font(Theme.caption).foregroundStyle(Theme.caution) }
                }
            }
            Button(model.basket.isEmpty ? tr("Move to Trash") : tr("Review %1$@…", model.basketSizeText)) { confirming = model.removalReview() }
                .buttonStyle(PillButtonStyle(prominent: true))
                .disabled(model.basket.isEmpty || model.working || model.stopping)
        }
    }

    // MARK: Folders

    @ViewBuilder var browse: some View {
        if let t = model.tree, let f = model.folder {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    // The page's hero: the folder drawn to scale.
                    VStack(alignment: .leading, spacing: Theme.Space.m) {
                        HStack(spacing: Theme.Space.s) {
                            pathBar(t)
                            Spacer(minLength: 0)
                            Text(f.entry.sizeText).font(Theme.figure(.large))
                                .foregroundStyle(Theme.textPrimary).fixedSize()
                                .contentTransition(.numericText())
                            if let backend = ai.backend, !SpaceLens.isVirtual(model.path), !f.children.isEmpty {
                                Button { tidying = folderQuestion(f) } label: { Label(tr("Tidy with AI"), systemImage: "sparkles") }
                                    .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(model.working)
                                    .help(tr("Ask %1$@ which items in this folder can go", backend.label))
                            }
                        }
                        Treemap(entries: f.children, parentBytes: f.entry.bytes, picked: Set(model.basket.keys)) { e in
                            if e.isDir { model.open(e.path) }
                        }
                        .frame(height: 210)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
                    }
                    .padding(Theme.Space.m)
                    .glass()
                    LazyVStack(spacing: 0) {
                        ForEach(Array(f.children.enumerated()), id: \.element.id) { i, e in
                            if i > 0 { InspectorDivider(inset: 72) }
                            entryRow(e, of: f.entry.bytes)
                        }
                        if f.otherCount > 0 {
                            if !f.children.isEmpty { InspectorDivider(inset: 0) }
                            HStack {
                                Text(trCount(f.otherCount, "%1$@ smaller item", "%1$@ smaller items")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                                Spacer()
                                // Ten tiny items reading "0 B" looks like a measuring error; say how small they are.
                                Text(f.otherBytes < 1_000_000 ? tr("under 1 MB in all") : ByteFormat.string(f.otherBytes))
                                    .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                            }
                            .padding(.horizontal, Theme.Space.m + 2).padding(.vertical, Theme.Space.s)
                        }
                        if f.children.isEmpty && f.otherCount == 0 && f.entry.effectiveSizeState == .complete {
                            EmptyState(symbol: "folder", title: tr("Empty"))
                        }
                    }
                    .glass()
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                }
                .pageColumn().padding(.bottom, Theme.Space.xl)
            }
        } else if model.scanning || model.loadingSaved {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    RoundedRectangle(cornerRadius: Theme.radiusSmall + 2, style: .continuous).fill(Theme.surface).frame(height: 220)
                        .overlay(Text(model.loadingSaved ? tr("Loading saved results…")
                                      : model.root == "/" ? tr("Measuring the whole disk once; after that every folder opens at once.")
                                      : tr("Measuring your home folder once; after that every folder opens at once."))
                            .font(Theme.secondary).foregroundStyle(Theme.textTertiary).multilineTextAlignment(.center).padding())
                    SkeletonList(rows: 6)
                }
                .pageColumn().padding(.bottom, Theme.Space.xl)
            }
        } else {
            EmptyState(symbol: "exclamationmark.triangle", title: tr("This location could not be measured. Check access and scan again."))
                .frame(maxHeight: .infinity)
        }
    }

    /// The startup disk's name, as Finder shows it.
    static let diskName = (try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? "Macintosh HD"

    func pathBar(_ t: SpaceTree) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xs) {
                if model.path != t.root {
                    Button { model.open((model.path as NSString).deletingLastPathComponent) } label: {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)).frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).accessibilityLabel(tr("Back")).help(tr("Back"))
                }
                let trail = t.trail(to: model.path)
                ForEach(Array(trail.enumerated()), id: \.element.path) { i, e in
                    if i > 0 { Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(Theme.textTertiary) }
                    Button { model.open(e.path) } label: {
                        Text(i == 0 ? (t.root == "/" ? Self.diskName : "~") : (e.path == model.home ? "~" : e.name)).font(i == trail.count - 1 ? Theme.sectionTitle : Theme.secondary)
                            .foregroundStyle(i == trail.count - 1 ? Theme.textPrimary : Theme.textSecondary).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                }
                if t.root == "/", model.path != model.home, !model.path.hasPrefix(model.home + "/"), t.folder(model.home) != nil {
                    Button { model.open(model.home) } label: { Label(tr("Home folder"), systemImage: "house") }
                        .buttonStyle(PillButtonStyle()).controlSize(.small).padding(.leading, Theme.Space.s)
                }
            }
        }
    }

    func entryRow(_ e: SpaceEntry, of total: Int64) -> some View {
        let picked = model.basket[e.path] != nil || model.isCovered(e.path)
        let refusal = model.shownRefusal(e.path)
        let canOpen = e.isDir && model.tree?.folder(e.path) != nil
        return HStack(spacing: Theme.Space.s + 2) {
            tick(e.path, bytes: e.bytes, picked: picked, refusal: refusal, name: e.name)
            Image(nsImage: NSWorkspace.shared.icon(forFile: e.path)).resizable().frame(width: 22, height: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                // Grouped digits: "4,233,389 files" reads at a glance, "4233389" does not.
                let detail = [e.isDir ? tr(e.files == 1 ? "%1$@ file" : "%1$@ files", e.files.formatted()) : nil, e.newest.map { tr("changed %1$@", AgeFormat.string($0)) }]
                    .compactMap { $0 }.joined(separator: " · ")
                // No empty second line: a row without details keeps its name centred like the others.
                if !detail.isEmpty {
                    Text(detail).font(Theme.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
            .frame(minHeight: 34)
            Spacer(minLength: Theme.Space.s)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.surfaceRaised)
                    Capsule().fill(Theme.accent.opacity(0.8))
                        .frame(width: g.size.width * min(1, max(0, CGFloat(Double(e.bytes) / Double(max(total, 1))))))
                }
            }
            .frame(minWidth: 25, idealWidth: 64, maxWidth: 80, minHeight: 4, maxHeight: 4).accessibilityHidden(true)
            Text(e.sizeText).font(Theme.figure(.row, weight: .medium)).foregroundStyle(Theme.textPrimary)
                // Wide enough for "at least 38.9 GB", so the bars line up from row to row.
                .frame(minWidth: 112, alignment: .trailing)
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.textTertiary.opacity(canOpen ? 1 : 0))
                .frame(width: 14).accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.Space.m + 2).padding(.vertical, Theme.Space.s)
        .background(picked ? Theme.accent.opacity(0.07) : .clear)
        .contentShape(Rectangle())
        .hoverHighlight()
        .onTapGesture { if canOpen { model.open(e.path) } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(canOpen ? .isButton : [])
        .contextMenu { pathMenu(e.path) }
    }

    func tick(_ path: String, bytes: Int64, picked: Bool, refusal: String?, name: String, action: (() -> Void)? = nil) -> some View {
        SelectToggle(selected: picked, locked: refusal != nil && !picked, label: tr("Select %1$@", name)) {
            if let action { action() } else { model.toggle(path, bytes: bytes) }
        }
        .disabled(model.working || (model.isCovered(path) && model.basket[path] == nil))
        .help(refusal ?? ManualRemoval.caution(path) ?? (picked ? tr("Picked to move to the Trash") : tr("Pick to move to the Trash")))
    }

    @ViewBuilder func pathMenu(_ path: String) -> some View {
        Button(tr("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        Button(tr("Copy path")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(path, forType: .string) }
        if ai.backend != nil, !SpaceLens.isVirtual(path) {
            Divider()
            Button(tr("Ask AI…")) { asking = question(path) }
        }
    }

    func folderQuestion(_ f: SpaceFolder) -> LocalAIFolderQuestion {
        LocalAIFolderQuestion(path: f.entry.path, bytes: f.entry.bytes,
                              items: f.children.map { e in
                                  .init(name: e.name, path: e.path, isDir: e.isDir, bytes: e.bytes, files: e.files, modified: e.newest, locked: model.refusal(e.path))
                              }, otherCount: f.otherCount, otherBytes: f.otherBytes, home: model.home)
    }

    func question(_ path: String) -> LocalAIQuestion {
        let folder = model.tree?.folder(path)
        let file = model.tree?.large.first { $0.path == path }
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return LocalAIQuestion(title: (path as NSString).lastPathComponent, path: path,
                               bytes: folder?.entry.bytes ?? file?.bytes ?? (attrs?[.size] as? NSNumber)?.int64Value,
                               modified: folder?.entry.newest ?? file?.modified ?? attrs?[.modificationDate] as? Date,
                               children: folder.map { $0.children.map { "\($0.name) (\($0.sizeText))" } } ?? LocalAIQuestion.names(in: path),
                               blocked: model.refusal(path), home: model.home)
    }

    // MARK: Large files

    var largeFiles: [LargeFile] {
        let all = model.tree?.large ?? []
        guard olderThan > 0 else { return all }
        let cutoff = Date().addingTimeInterval(-Double(olderThan) * 86400)
        return all.filter { f in
            SpaceLens.notOpened(since: cutoff, lastOpened: model.lastOpened[f.path] ?? nil)
        }
    }

    @ViewBuilder var largeList: some View {
        let files = largeFiles
        let pickable = files.filter { model.basket[$0.path] != nil || model.pickable($0.path) }
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                HStack(spacing: Theme.Space.s) {
                    SelectAllButton(title: tr("Large files"), available: pickable.count,
                                    selected: pickable.filter { model.basket[$0.path] != nil }.count,
                                    selectAll: { model.pick(pickable.map { ($0.path, $0.bytes) }) },
                                    clear: { model.unpick(pickable.map(\.path)) })
                        .disabled(model.working)
                    InfoButton(text: model.root == "/" ? tr("Files of 100 MB or more on this disk.") : tr("Files of 100 MB or more in your home folder."))
                    Spacer()
                    if model.loadingLastOpened { ProgressView().controlSize(.small).accessibilityLabel(tr("Checking last opened dates")) }
                    Picker(tr("Not opened for"), selection: $olderThan) {
                        Text(tr("Any last-opened date")).tag(0)
                        Text(tr("Not opened for 3 months")).tag(90)
                        Text(tr("Not opened for a year")).tag(365)
                    }
                    .pickerStyle(.menu).labelsHidden().fixedSize().controlSize(.small)
                    .accessibilityLabel(tr("Not opened for"))
                }
                .padding(.horizontal, Theme.Space.m).padding(.vertical, Theme.Space.s)
                .glass()
                if olderThan > 0 {
                    let unknown = (model.tree?.large ?? []).filter { (model.lastOpened[$0.path] ?? nil) == nil }.count
                    if unknown > 0 {
                        Text(tr("%1$@ files have no known last opened date and are excluded from this filter.", String(unknown)))
                            .font(Theme.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if files.isEmpty {
                    if model.tree == nil { SkeletonList(rows: 6) } else { EmptyState(symbol: "doc", title: tr("No matching items")) }
                } else {
                    RowList(items: files, inset: 76) { largeRow($0) }
                }
            }
            .pageColumn().padding(.bottom, Theme.Space.xl)
        }
    }

    func largeRow(_ f: LargeFile) -> some View {
        let picked = model.basket[f.path] != nil || model.isCovered(f.path)
        let name = (f.path as NSString).lastPathComponent
        let opened = model.lastOpened[f.path] ?? nil
        return HStack(spacing: Theme.Space.s + 2) {
            tick(f.path, bytes: f.bytes, picked: picked, refusal: model.shownRefusal(f.path), name: name)
            Image(nsImage: NSWorkspace.shared.icon(forFile: f.path)).resizable().frame(width: 22, height: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                Text(FS.tilde((f.path as NSString).deletingLastPathComponent)).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: Theme.Space.s)
            VStack(alignment: .trailing, spacing: 2) {
                Text(ByteFormat.string(f.bytes)).font(Theme.figure(.row)).foregroundStyle(Theme.textPrimary)
                Text(opened.map { tr("opened %1$@", AgeFormat.string($0)) } ?? tr("changed %1$@", AgeFormat.string(f.modified)))
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, Theme.Space.m + 2).padding(.vertical, Theme.Space.s)
        .background(picked ? Theme.accent.opacity(0.07) : .clear)
        .hoverHighlight()
        .contextMenu { pathMenu(f.path) }
    }

    // MARK: Duplicates

    /// Keep the entire comparison group visible when any of its paths matches, including the retained reference.
    static func matchingGroups(_ groups: [DuplicateGroup], query: String, selectedOnly: Bool, picked: Set<String>) -> [DuplicateGroup] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return groups.filter { group in
            (!selectedOnly || group.paths.contains(where: picked.contains)) &&
                (query.isEmpty || group.paths.contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    private var visibleDuplicateGroups: [DuplicateGroup] {
        Self.matchingGroups(model.duplicates ?? [], query: duplicateQuery, selectedOnly: selectedGroupsOnly, picked: Set(model.basket.keys))
    }

    @ViewBuilder var duplicateList: some View {
        let groups = visibleDuplicateGroups
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.m) {
                if model.findingDuplicates || model.duplicates != nil {
                    if model.duplicates?.isEmpty == false {
                        HStack(spacing: Theme.Space.m) {
                            SearchField(text: $duplicateQuery, prompt: tr("Search names or paths"))
                            Toggle(tr("Selected"), isOn: $selectedGroupsOnly).toggleStyle(.checkbox)
                                .accessibilityIdentifier("duplicates-show-selected")
                        }
                    }
                    HStack(spacing: Theme.Space.s) {
                        if model.duplicates?.isEmpty == false && !model.findingDuplicates {
                            let copies = groups.flatMap { $0.paths.dropFirst() }
                            let selected = copies.filter { model.basket[$0] != nil }
                            SelectAllButton(title: tr("Matching groups: %1$@", String(groups.count)), available: copies.count,
                                            selected: selected.count,
                                            selectAll: { model.pickAllButOldest(in: groups) },
                                            clear: { model.unpick(copies) })
                                .disabled(model.working || groups.isEmpty)
                            if !selected.isEmpty && selected.count < copies.count {
                                Button(tr("Deselect visible")) { model.unpick(selected) }
                                    .buttonStyle(.borderless).disabled(model.working)
                            }
                        } else {
                            Text(tr("Duplicates")).font(Theme.sectionTitle).foregroundStyle(Theme.textSecondary)
                        }
                        InfoButton(text: tr("Identical files of 1 MB or more in Desktop, Documents, Downloads, Movies, Music and Pictures, compared byte for byte."))
                        Spacer()
                        if model.findingDuplicates {
                            Button(tr(model.stoppingDuplicates ? "Stopping…" : "Stop")) { model.stopDuplicates() }
                                .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(model.stoppingDuplicates)
                        } else {
                            Button(tr("Look again")) { model.findDuplicates() }
                                .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(model.working)
                        }
                    }
                    .padding(.horizontal, Theme.Space.m).padding(.vertical, Theme.Space.s)
                    .glass()
                }
                if model.findingDuplicates {
                    NoticeBanner(text: model.duplicateProgress.map { p in p.total > 0 ? "\(p.stage) \(p.done)/\(p.total)" : p.stage } ?? tr("Looking…"), busy: true)
                    SkeletonList(rows: 4)
                } else {
                    if model.duplicateStopped {
                        Label(tr("Duplicate scan stopped. Displayed results may be out of date; run it again."), systemImage: "pause.circle")
                            .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                    }
                    if let report = model.duplicateReport, !report.complete {
                        Label(tr("Duplicate scan is incomplete. Some locations could not be compared."), systemImage: "exclamationmark.triangle")
                            .font(Theme.secondary).foregroundStyle(Theme.caution)
                        DisclosureGroup(tr("Locations requiring another check")) {
                            ForEach(Array(report.issues.enumerated()), id: \.offset) { _, issue in
                                Text(FS.tilde(issue.path) + ": " + issue.reason).font(Theme.caption).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                            }
                            if report.omittedIssueCount > 0 {
                                Text(tr("%1$@ additional scan issues were omitted.", String(report.omittedIssueCount))).font(Theme.caption)
                            }
                        }
                        .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                    }
                    if let allGroups = model.duplicates {
                        if groups.isEmpty && !allGroups.isEmpty {
                            EmptyState(symbol: "line.3.horizontal.decrease.circle", title: tr("No matching items"))
                            Button(tr("Clear filters")) { duplicateQuery = ""; selectedGroupsOnly = false }.buttonStyle(PillButtonStyle())
                        } else if groups.isEmpty {
                            if model.duplicateReport?.complete == true && !model.duplicateStopped {
                                EmptyState(symbol: "checkmark.circle", title: tr("No duplicate files found."))
                            } else {
                                EmptyState(symbol: "questionmark.circle", title: tr("No confirmed duplicate groups in this incomplete scan."))
                            }
                        } else {
                            Label(tr("%1$@ could be freed by keeping one copy of each.", model.duplicateSizeText(in: groups)), systemImage: "doc.on.doc")
                                .font(Theme.heading).foregroundStyle(Theme.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, Theme.Space.xs)
                            ForEach(groups) { duplicateCard($0) }
                        }
                    } else {
                        HStack(alignment: .top, spacing: Theme.Space.l) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 24, weight: .medium)).foregroundStyle(Theme.accent)
                                .frame(width: 48, height: 48)
                                .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: Theme.Space.s) {
                                HStack(spacing: Theme.Space.xs) {
                                    Text(tr("Duplicates")).font(Theme.heading).foregroundStyle(Theme.textPrimary)
                                    InfoButton(text: tr("Identical files of 1 MB or more in Desktop, Documents, Downloads, Movies, Music and Pictures, compared byte for byte."))
                                }
                                Text(tr("Identical files of 1 MB or more in Desktop, Documents, Downloads, Movies, Music and Pictures, compared byte for byte."))
                                    .font(Theme.body).foregroundStyle(Theme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button(tr("Find duplicates")) { model.findDuplicates() }
                                    .buttonStyle(PillButtonStyle(prominent: true)).disabled(model.working)
                                    .padding(.top, Theme.Space.xs)
                            }
                        }
                        .padding(Theme.Space.l)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .glass()
                    }
                }
            }
            .pageColumn().padding(.bottom, Theme.Space.xl)
        }
    }

    func duplicateCard(_ g: DuplicateGroup) -> some View {
        let copies = Array(g.paths.dropFirst())
        let pickedCount = copies.filter { model.basket[$0] != nil }.count
        return InspectorPanel {
            HStack(spacing: Theme.Space.s) {
                Button {
                    if pickedCount == copies.count { model.unpick(copies) } else { model.pickAllButOldest(in: g) }
                } label: {
                    SelectionBox(state: pickedCount == 0 ? .none : pickedCount >= copies.count ? .all : .some)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(model.working)
                .contextMenu {
                    Button(tr("Deselect visible")) { model.unpick(copies) }.disabled(pickedCount == 0 || model.working)
                }
                .accessibilityLabel(tr("Select all in %1$@", (g.paths.first.map { ($0 as NSString).lastPathComponent }) ?? ""))
                .accessibilityValue(tr("%1$@ of %2$@ selected", String(pickedCount), String(copies.count)))
                Text((g.paths.first.map { ($0 as NSString).lastPathComponent }) ?? "").font(Theme.rowTitle)
                    .foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(tr("%1$@ copies of %2$@", String(g.paths.count), ByteFormat.string(g.size))).font(Theme.caption.monospacedDigit())
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, Theme.Space.m + 2).padding(.vertical, Theme.Space.s)
            ForEach(Array(g.paths.enumerated()), id: \.element) { i, p in
                let picked = model.basket[p] != nil || model.isCovered(p)
                let refusal = i == 0 ? tr("This copy is kept as the comparison reference") : model.shownRefusal(p)
                InspectorDivider(inset: 46)
                HStack(spacing: Theme.Space.s) {
                    tick(p, bytes: g.privateBytes?[p] ?? 0, picked: picked, refusal: refusal, name: (p as NSString).lastPathComponent, action: { model.toggleDuplicate(p, group: g) })
                    VStack(alignment: .leading, spacing: 3) {
                        Text(FS.tilde(p)).font(Theme.mono).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled).help(p)
                        if i > 0, let reason = refusal {
                            Label(reason, systemImage: "lock.fill").font(Theme.caption).foregroundStyle(Theme.caution)
                        }
                    }
                    if i == 0 {
                        StatusTag(text: picked ? tr("Selected for removal elsewhere") : tr("Keep this copy") + " · " + tr("oldest"),
                                  color: picked ? Theme.caution : Theme.good)
                    }
                    Spacer(minLength: Theme.Space.xs)
                    if i > 0, let bytes = g.privateBytes?[p] {
                        Text(tr("%1$@ reclaimable", ByteFormat.string(bytes))).font(Theme.caption.monospacedDigit())
                            .foregroundStyle(Theme.textSecondary).fixedSize()
                    }
                }
                .padding(.leading, Theme.Space.m + 2 + 16).padding(.trailing, Theme.Space.m + 2).padding(.vertical, 4)
                .background(picked ? Theme.accent.opacity(0.07) : .clear)
                .contextMenu { pathMenu(p) }
            }
        }
    }
}

/// A one-level treemap of a folder: each child a tile with area by size. Clicking a folder opens it.
struct Treemap: View {
    let entries: [SpaceEntry]
    let parentBytes: Int64
    let picked: Set<String>
    let open: (SpaceEntry) -> Void

    var body: some View {
        GeometryReader { g in
            let shown = Array(entries.prefix(60))
            let rects = Self.squarify(shown.map { Double(max($0.bytes, 1)) }, in: CGRect(origin: .zero, size: g.size),
                                      total: Double(max(parentBytes, 1)))
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Theme.surface)
                ForEach(shown.indices, id: \.self) { i in tile(shown[i], rects[i], index: i) }
            }
        }
    }

    func tile(_ e: SpaceEntry, _ r: CGRect, index: Int) -> some View {
        let hue = e.isDir ? 0.5 + Double(index % 6) * 0.035 : 0.62
        let color = Color(hue: hue, saturation: e.isDir ? 0.55 : 0.2, brightness: 0.55 - Double(index % 3) * 0.06)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(picked.contains(e.path) ? Theme.danger.opacity(0.55) : color)
            if r.width > 54 && r.height > 28 {
                VStack(alignment: .leading, spacing: 0) {
                    Text(e.name).font(Theme.label).lineLimit(1)
                    // One line: a narrow tile shrinks the size a little rather than splitting "20.4 GB" across lines.
                    Text(e.sizeText).font(Theme.caption.monospacedDigit()).opacity(0.7).lineLimit(1).minimumScaleFactor(0.75)
                }
                .foregroundStyle(.white).padding(5)
            }
        }
        .frame(width: max(0, r.width - 2), height: max(0, r.height - 2))
        .offset(x: r.minX + 1, y: r.minY + 1)
        .contentShape(Rectangle())
        .onTapGesture { open(e) }
        .help("\(e.name) · \(e.sizeText)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(e.name), \(e.sizeText)")
        .accessibilityAddTraits(e.isDir ? .isButton : [])
    }

    /// Squarified treemap (Bruls, Huizing, van Wijk): rows of tiles kept close to square. Values are
    /// sorted biggest first; space for what is not shown (`total` minus the values) is left empty.
    static func squarify(_ values: [Double], in bounds: CGRect, total: Double) -> [CGRect] {
        guard !values.isEmpty, bounds.width > 0, bounds.height > 0 else { return values.map { _ in .zero } }
        let sum = values.reduce(0, +)
        // The shown items fill the share of the box they hold of the folder.
        let share = min(1, max(sum / max(total, sum), 0.05))
        var rect = bounds
        if bounds.width >= bounds.height { rect.size.width *= share } else { rect.size.height *= share }
        let scale = Double(rect.width * rect.height) / sum
        let areas = values.map { $0 * scale }
        var out: [CGRect] = []
        var row: [Double] = []
        var i = 0

        func worst(_ row: [Double], _ side: Double) -> Double {
            let s = row.reduce(0, +)
            guard s > 0, let mx = row.max(), let mn = row.min() else { return .infinity }
            return max(side * side * mx / (s * s), (s * s) / (side * side * mn))
        }
        func layout(_ row: [Double]) {
            let s = row.reduce(0, +)
            if rect.width >= rect.height {
                let w = CGFloat(s) / rect.height
                var y = rect.minY
                for a in row {
                    let h = CGFloat(a) / w
                    out.append(CGRect(x: rect.minX, y: y, width: w, height: h)); y += h
                }
                rect = CGRect(x: rect.minX + w, y: rect.minY, width: max(0, rect.width - w), height: rect.height)
            } else {
                let h = CGFloat(s) / rect.width
                var x = rect.minX
                for a in row {
                    let w = CGFloat(a) / h
                    out.append(CGRect(x: x, y: rect.minY, width: w, height: h)); x += w
                }
                rect = CGRect(x: rect.minX, y: rect.minY + h, width: rect.width, height: max(0, rect.height - h))
            }
        }
        while i < areas.count {
            let side = Double(min(rect.width, rect.height))
            let a = areas[i]
            if row.isEmpty || worst(row + [a], side) <= worst(row, side) {
                row.append(a); i += 1
            } else {
                layout(row); row = []
            }
        }
        if !row.isEmpty { layout(row) }
        return out
    }
}

/// The Space Lens confirmation: the Trash by default, or deleted for good when the user says so here.
struct ManualRemovalSheet: View {
    let review: ManualRemovalReview
    let confirm: (Bool) -> Void
    let cancel: () -> Void
    @State private var permanent = false

    var body: some View {
        let count = trCount(review.selection.count, "%1$@ item", "%1$@ items")
        ConfirmSheet(title: permanent ? tr("Delete %1$@ permanently?", review.sizeText) : tr("Move %1$@ to the Trash?", review.sizeText),
                     summary: permanent
                        ? tr("%1$@ you picked are deleted right away, without going to the Trash. Each one is checked again first; anything a program has open is skipped.", count)
                        : tr("%1$@ you picked go to the Trash. Each one is checked again first; anything a program has open is skipped.", count),
                     destructive: permanent || !review.cautions.isEmpty,
                     heading: permanent ? tr("What will be deleted") : tr("What will be moved to the Trash"), lines: review.lines,
                     detailLines: review.cautions,
                     footnote: permanent
                        ? tr("This cannot be undone: nothing goes to the Trash and Thermo cannot put it back. Deletions are listed in ~/Library/Logs/Thermo/clean.log.")
                        : tr("You can put them back from the Trash. Moves are listed in ~/Library/Logs/Thermo/clean.log."),
                     confirmTitle: permanent ? tr("Delete Permanently") : tr("Move to Trash"),
                     accessory: AnyView(Toggle(tr("Delete permanently, skip the Trash"), isOn: $permanent).toggleStyle(.checkbox)),
                     confirm: { confirm(permanent) }, cancel: cancel)
    }
}

/// "Tidy with AI": one question for the whole folder, a verdict per item, and the user decides what
/// to tick. Ticked items only join the basket; removing still goes through the normal review.
struct AIFolderReviewSheet: View {
    let question: LocalAIFolderQuestion
    @ObservedObject var model: SpaceLensModel
    let close: () -> Void
    @ObservedObject private var store = LocalAIStore.shared
    @State private var phase: Phase = .idle
    @State private var chosen: Set<String> = []

    enum Phase: Equatable { case idle, preview, asking, answered(LocalAIFolderAnswer), failed(String) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            HStack(spacing: Theme.Space.m) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: question.path)).resizable().frame(width: 32, height: 32).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("Tidy this folder with AI")).font(Theme.heading).foregroundStyle(Theme.textPrimary)
                    Text(FS.tilde(question.path)).font(Theme.mono).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if let b = question.bytes { Text(ByteFormat.string(b)).font(Theme.figure(.metric)).foregroundStyle(Theme.textPrimary) }
            }
            content
            footer
        }
        .padding(Theme.Space.xl)
        .frame(width: 620)
        .frame(minHeight: 260, maxHeight: 640)
        .onAppear {
            guard phase == .idle, let backend = store.backend else { return }
            if store.consented { ask(backend) } else { phase = .preview }
        }
    }

    @ViewBuilder var content: some View {
        switch phase {
        case .idle:
            Text(tr("No AI found on this Mac.")).font(Theme.secondary).foregroundStyle(Theme.textTertiary)
        case .preview:
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text(tr("Sent to %1$@", store.backend?.label ?? "")).font(Theme.sectionTitle).foregroundStyle(Theme.textSecondary)
                ScrollView {
                    Text(question.facts).font(Theme.mono).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                }.frame(maxHeight: 280)
                Text(tr("Only these facts are sent, never file contents. The AI may pass them to the cloud model it uses."))
                    .font(Theme.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
        case .asking:
            HStack(spacing: Theme.Space.s) {
                ProgressView().controlSize(.small)
                Text(tr("Asking %1$@ about %2$@…", store.backend?.label ?? "", trCount(question.items.count, "%1$@ item", "%1$@ items")))
                    .font(Theme.caption).foregroundStyle(Theme.textTertiary)
            }
            .frame(maxWidth: .infinity, minHeight: 120)
        case .answered(let a):
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if !a.summary.isEmpty {
                    Text(a.summary).font(Theme.secondary).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(rows(a).enumerated()), id: \.element.item.path) { i, row in
                            if i > 0 { InspectorDivider(inset: 0) }
                            itemRow(row.item, row.answer)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous).fill(Theme.surface))
                Text(tr("AI answer · %1$@. AI can be wrong: ticked items only join your picks, and nothing is removed until you review it.", a.source))
                    .font(Theme.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
        case .failed(let why):
            Text(why).font(Theme.secondary).foregroundStyle(Theme.caution).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder var footer: some View {
        HStack {
            if case .failed = phase, let backend = store.backend {
                Button(tr("Try again")) { ask(backend) }.buttonStyle(PillButtonStyle())
            }
            Spacer()
            Button(tr("Cancel"), action: close).keyboardShortcut(.cancelAction)
            switch phase {
            case .preview:
                Button(tr("Send")) { store.consented = true; if let b = store.backend { ask(b) } }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            case .answered:
                let picked = question.items.filter { chosen.contains($0.path) }
                Button(picked.isEmpty ? tr("Tick") : tr("Tick %1$@ (%2$@)", trCount(picked.count, "%1$@ item", "%1$@ items"),
                                                          ByteFormat.string(picked.reduce(0) { $0 + $1.bytes }))) {
                    model.pick(Dictionary(picked.map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a })); close()
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(picked.isEmpty)
            default:
                EmptyView()
            }
        }
    }

    struct Row { let item: LocalAIFolderQuestion.Item; let answer: LocalAIAnswer? }

    /// Can-delete first, then check-first, keep, and anything the AI skipped; biggest first within each.
    func rows(_ a: LocalAIFolderAnswer) -> [Row] {
        func rank(_ v: LocalAIAnswer.Verdict?) -> Int { switch v { case .delete: 0; case .careful: 1; case .keep: 2; case nil: 3 } }
        return question.items.map { Row(item: $0, answer: a.verdicts[$0.path]) }
            .sorted { (rank($0.answer?.verdict), -$0.item.bytes) < (rank($1.answer?.verdict), -$1.item.bytes) }
    }

    func itemRow(_ item: LocalAIFolderQuestion.Item, _ answer: LocalAIAnswer?) -> some View {
        let already = model.basket[item.path] != nil || model.isCovered(item.path)
        let lock = model.refusal(item.path)
        return HStack(alignment: .top, spacing: Theme.Space.s + 2) {
            SelectToggle(selected: already || chosen.contains(item.path), locked: lock != nil && !already, label: tr("Select %1$@", item.name)) {
                if chosen.contains(item.path) { chosen.remove(item.path) } else { chosen.insert(item.path) }
            }
            .disabled(already || lock != nil)
            .help(lock ?? (already ? tr("Already picked") : ManualRemoval.caution(item.path) ?? tr("Pick to move to the Trash")))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Theme.Space.s) {
                    if let answer {
                        let (text, color) = AskAIPanel.verdict(answer.verdict)
                        Text(text).font(Theme.label).foregroundStyle(color)
                            .padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(color.opacity(0.15)))
                    }
                    Text(item.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: Theme.Space.s)
                    Text(ByteFormat.string(item.bytes)).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                }
                Text(answer?.reason ?? tr("The AI did not judge this item.")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let how = answer?.how {
                    HStack(spacing: Theme.Space.xs) {
                        Text(how).font(Theme.mono).foregroundStyle(Theme.textPrimary).textSelection(.enabled).lineLimit(2)
                        Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(how, forType: .string) } label: {
                            Image(systemName: "doc.on.doc")
                        }.buttonStyle(.borderless).help(tr("Copy"))
                    }
                }
                if let lock { Text(tr("Thermo still won't remove it: %1$@", lock)).font(Theme.caption).foregroundStyle(Theme.caution) }
            }
        }
        .padding(.horizontal, Theme.Space.m).padding(.vertical, Theme.Space.s)
    }

    func ask(_ backend: LocalAIBackend) {
        guard let operation=model.work.beginOperation() else{return}
        phase = .asking
        Task {
            defer{model.work.endOperation(operation)}
            do {
                let a = try await LocalAI.review(question, using: backend)
                // Start with what the AI says can go and Thermo allows; the user changes the rest.
                chosen = Set(a.verdicts.filter { $0.value.verdict == .delete && model.pickable($0.key) && model.basket[$0.key] == nil }.keys)
                phase = .answered(a)
            } catch { phase = .failed(error.localizedDescription) }
        }
    }
}
