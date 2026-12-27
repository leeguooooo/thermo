import Foundation
import CoreServices

struct SearchFileChange: Sendable {
    let path: String
    var directory = false
    /// A folder that appeared, moved or changed access: its contents need reading, not just its name.
    var recursive = false
}

/// Changes waiting for one pass, as folders to list and folders to read completely.
struct SearchPendingChanges {
    /// Folders whose direct children are compared with the index.
    var folders: Set<String> = []
    /// Folders read with everything below them. Unless it is a root, the parent is listed as well.
    var rescans: Set<String> = []
    var isEmpty: Bool { folders.isEmpty && rescans.isEmpty }

    mutating func record(_ change: SearchFileChange, filter: SearchPathFilter) {
        var change = change
        guard change.path != filter.root else {
            if change.recursive { rescans.insert(filter.root) } else { folders.insert(filter.root) }
            return
        }
        // Everything inside an app belongs to its one row.
        let parts = change.path.utf8.dropFirst(SearchPaths.childrenPrefix(filter.root).utf8.count).split(separator: UInt8(ascii: "/"))
        if let app = parts.dropLast().first(where: { String($0)?.lowercased().hasSuffix(".app") == true }) {
            change = SearchFileChange(path: String(change.path[..<app.endIndex]), directory: true)
        }
        let folder = SearchPaths.parent(change.path)
        if filter.preferences.respectIgnoreFiles, SearchIgnoreRule.fileNames.contains((change.path as NSString).lastPathComponent) {
            filter.reset()
            if filter.acceptsChildren(of: folder) { rescan(folder, root: filter.root) }
            return
        }
        guard filter.accepts(change.path, directory: change.directory) else { return }
        folders.insert(folder)
        if change.directory, change.recursive { rescans.insert(change.path) }
    }
    mutating func rescan(_ folder: String, root: String) {
        rescans.insert(folder)
        if folder != root { folders.insert(SearchPaths.parent(folder)) }
    }
    /// Drops what a complete read of an enclosing folder already covers.
    mutating func prune() {
        let rescans = rescans
        func covered(_ path: String) -> Bool {
            var parent = path
            while parent != "/", !parent.isEmpty {
                parent = SearchPaths.parent(parent)
                if rescans.contains(parent) { return true }
            }
            return false
        }
        folders = folders.filter { !rescans.contains($0) && !covered($0) }
        self.rescans = rescans.filter { !covered($0) }
    }
    /// Too many separate places become complete reads of their common parents, deepest first.
    mutating func collapse(limit: Int, roots: [String]) {
        guard folders.count + rescans.count > limit else { return }
        prune()
        while folders.count + rescans.count > limit / 2 {
            let places = folders.union(rescans).subtracting(roots).map { (path: $0, depth: $0.utf8.filter { $0 == UInt8(ascii: "/") }.count) }
            guard let deepest = places.map(\.depth).max() else { return }
            for (path, depth) in places where depth == deepest {
                folders.remove(path); rescans.remove(path)
                if let root = roots.first(where: { SearchPaths.isWithin(path, root: $0) }) { rescan(SearchPaths.parent(path), root: root) }
            }
            prune()
        }
    }
    func within(_ root: String) -> SearchPendingChanges {
        SearchPendingChanges(folders: folders.filter { SearchPaths.isWithin($0, root: root) }, rescans: rescans.filter { SearchPaths.isWithin($0, root: root) })
    }
}

/// File events schedule metadata reconciliation, never search-time filesystem walks.
public final class SearchFileWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "dev.thermo.search.events", qos: .utility)
    private let changed: @Sendable ([SearchFileChange], Bool) -> Void
    init(roots: [String], changed: @escaping @Sendable ([SearchFileChange], Bool) -> Void) throws {
        self.changed = changed
        guard !roots.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, context, count, rawPaths, flags, _ in
            guard let context else { return }
            let owner = Unmanaged<SearchFileWatcher>.fromOpaque(context).takeUnretainedValue()
            let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            var changes: [SearchFileChange] = [], rescan = false
            let moved = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemInodeMetaMod)
            let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
            for i in 0..<count {
                if flags[i] & lost != 0 { rescan = true }
                changes.append(SearchFileChange(path: String(cString: paths[i]), directory: flags[i] & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0,
                                                recursive: flags[i] & moved != 0))
            }
            owner.changed(changes, rescan)
        }
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, roots as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)) else {
            throw SearchFailure("Could not watch the search folders. Use Refresh to reconcile changes.")
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); self.stream = nil
            throw SearchFailure("Could not watch the search folders. Use Refresh to reconcile changes.")
        }
    }
    deinit {
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); queue.sync {}; FSEventStreamRelease(stream) }
    }
}

public final class SearchIndexer: @unchecked Sendable {
    public let store: SearchStore
    private let queue = DispatchQueue(label: "dev.thermo.search.index", qos: .utility)
    private let eventQueue = DispatchQueue(label: "dev.thermo.search.changes", qos: .utility)
    private let stateLock = NSLock()
    private var token = SearchCancellation()
    private var watcher: SearchFileWatcher?
    private var applicationWatcher: SearchFileWatcher?
    private var timer: DispatchSourceTimer?
    private var pending = SearchPendingChanges()
    private var filters: [SearchPathFilter] = []
    private var pendingAll = false
    private var scheduled: DispatchWorkItem?
    private var applicationScheduled: DispatchWorkItem?
    private var applicationDue = 0.0, applicationLimit = 0.0
    /// Issues already passed on, by source. A dismissed message stays dismissed until it changes.
    private var reported: [String: Set<String>] = [:]
    private var stopped = false
    private let onChange: @Sendable (Bool, String?) -> Void
    public init(store: SearchStore, onChange: @escaping @Sendable (Bool, String?) -> Void = { _, _ in }) {
        self.store = store; self.onChange = onChange
    }
    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.reconcile(nil)
        }
        let timer = DispatchSource.makeTimerSource(queue: eventQueue)
        timer.schedule(deadline: .now() + 1800, repeating: 1800)
        timer.setEventHandler { [weak self] in self?.schedule(changes: [], all: true) }
        self.timer = timer; timer.resume()
    }
    public func stop() {
        stateLock.lock(); stopped = true; token.cancel(); stateLock.unlock()
        timer?.cancel(); timer = nil
        eventQueue.async { [weak self] in self?.scheduled?.cancel(); self?.scheduled = nil; self?.applicationScheduled?.cancel(); self?.applicationScheduled = nil }
        queue.async { [weak self] in self?.watcher = nil; self?.applicationWatcher = nil }
    }
    public func finishStopping() async {
        await withCheckedContinuation { done in
            eventQueue.async {
                self.queue.async { done.resume() }
            }
        }
    }
    /// `userInitiated` reports persisting issues again.
    public func refresh(userInitiated: Bool = false) {
        if userInitiated { queue.async { [weak self] in self?.reported.removeAll() } }
        schedule(changes: [], all: true)
    }
    public func refreshApplications() { scheduleApplications(after: 0.2) }
    /// Copying or updating an app takes a while, so the watcher waits until its folder has been quiet.
    /// `extending` only postpones a refresh that is already waiting.
    private func scheduleApplications(after delay: Double, extending: Bool = false) {
        eventQueue.async { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if self.applicationScheduled == nil {
                if extending { return }
                self.applicationLimit = now + (delay < 1 ? delay : 30)
            } else if delay < 1 {
                self.applicationLimit = min(self.applicationLimit, now + delay)
            }
            self.applicationDue = min(now + delay, self.applicationLimit)
            self.applicationScheduled?.cancel()
            let job = DispatchWorkItem { [weak self] in
                guard let self else { return }; self.applicationScheduled = nil
                self.queue.async { [weak self] in
                    guard let self else { return }
                    self.stateLock.lock(); let stopped = self.stopped; self.stateLock.unlock()
                    guard !stopped else { return }
                    // Apps are already in the index; refreshing their metadata is not "indexing" the
                    // user waits for, so the panel's indicator stays off. The queue is serial, so no
                    // folder reconcile is running while this reports idle.
                    do {
                        let report = ApplicationCatalog.scan()
                        try self.store.replaceApplications(report.items, complete: report.complete, unreadable: report.unreadable)
                        self.onChange(false, self.unreported(report.issues, from: "applications").first)
                    } catch { self.onChange(false, String(describing: error)) }
                }
            }
            self.applicationScheduled = job; self.eventQueue.asyncAfter(deadline: .now() + max(0, self.applicationDue - now), execute: job)
        }
    }
    /// Call on `queue`. A partial pass covers only some folders, so it does not clear earlier issues.
    private func unreported(_ issues: [String], from source: String, partial: Bool = false) -> [String] {
        let known = reported[source] ?? []
        reported[source] = partial ? known.union(issues) : Set(issues)
        return issues.filter { !known.contains($0) }
    }
    public func configure(_ preferences: SearchPreferences) {
        stateLock.lock(); token.cancel(); stateLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.reported.removeAll()
            do { try self.store.savePreferences(preferences); self.reconcile(nil) }
            catch { self.onChange(false, String(describing: error)) }
        }
    }
    private func installWatcher(_ preferences: SearchPreferences) throws {
        watcher = nil
        if applicationWatcher == nil {
            let applications = ApplicationCatalog.defaultRoots.map { SearchPaths.canonical($0.path) }.filter { FileManager.default.fileExists(atPath: $0) }
            applicationWatcher = try? SearchFileWatcher(roots: applications) { [weak self] changes, lost in
                self?.scheduleApplications(after: 3, extending: !lost && !changes.contains { ApplicationCatalog.affectsCatalog($0.path) })
            }
        }
        let index = store.directory.path
        eventQueue.async { [weak self] in
            self?.filters = preferences.roots.map { SearchPathFilter(root: $0, preferences: preferences, excluding: index) }
        }
        let available = preferences.roots.filter { FileManager.default.fileExists(atPath: $0) }
        watcher = try SearchFileWatcher(roots: available) { [weak self] changes, all in self?.schedule(changes: changes, all: all) }
    }
    private func schedule(changes: [SearchFileChange], all: Bool) {
        eventQueue.async { [weak self] in
            guard let self else { return }
            for change in changes {
                // Events carry physical paths, so resolving one again is rarely needed.
                var change = change
                var filter = self.filters.first { SearchPaths.isWithin(change.path, root: $0.root) }
                if filter == nil {
                    change = SearchFileChange(path: SearchPaths.entry(change.path), directory: change.directory, recursive: change.recursive)
                    filter = self.filters.first { SearchPaths.isWithin(change.path, root: $0.root) }
                }
                if let filter { self.pending.record(change, filter: filter) }
            }
            self.pending.collapse(limit: 512, roots: self.filters.map(\.root))
            self.pendingAll = self.pendingAll || all
            guard self.pendingAll || !self.pending.isEmpty, self.scheduled == nil else { return }
            let job = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let changes = self.pendingAll ? nil : self.pending
                self.pending = SearchPendingChanges(); self.pendingAll = false; self.scheduled = nil
                for filter in self.filters { filter.reset() }
                self.queue.async { [weak self] in self?.reconcile(changes) }
            }
            self.scheduled = job; self.eventQueue.asyncAfter(deadline: .now() + 1, execute: job)
        }
    }
    /// Scans everything when `changes` is nil.
    private func reconcile(_ changes: SearchPendingChanges?) {
        stateLock.lock()
        guard !stopped else { stateLock.unlock(); return }
        let cancellation = SearchCancellation(); token = cancellation
        stateLock.unlock()
        onChange(true, nil)
        var messages: [String] = []
        // Do not mark file errors as reported and then hide them behind
        // unrelated application metadata warnings.
        defer { onChange(false, messages.isEmpty ? nil : messages.joined(separator: "\n")) }
        do {
            let preferences = try store.preferences()
            var covered = true
            if changes == nil {
                do { try installWatcher(preferences); reported["watcher"] = nil } catch { messages += unreported([String(describing: error)], from: "watcher") }
                let apps = ApplicationCatalog.scan(cancellation: cancellation)
                try store.replaceApplications(apps.items, complete: apps.complete, unreadable: apps.unreadable)
                if cancellation.isCancelled { return }
                messages += unreported(apps.issues, from: "applications").prefix(1)
                covered = apps.complete
                onChange(true, nil)
            }
            for root in preferences.roots {
                if cancellation.isCancelled { return }
                if let own = changes?.within(root), !own.rescans.contains(root) {
                    if !own.isEmpty { messages += try reconcile(own, in: root, preferences: preferences, cancellation: cancellation).prefix(1) }
                    continue
                }
                let generation = UUID().uuidString
                let report = try scan(root, folder: root, generation: generation, preferences: preferences, cancellation: cancellation)
                try store.finishScan(root: root, generation: generation, complete: report.reconcilable && !cancellation.isCancelled, unreadable: report.unreadable)
                if cancellation.isCancelled { return }
                try store.markRoot(root, count: report.count, issue: report.issues.first, available: report.available, completed: report.complete)
                messages += unreported(report.issues, from: root).prefix(1)
                covered = covered && report.reconcilable
            }
            if changes == nil, covered { try store.markKeysCurrent() }
        } catch is CancellationError { }
        catch { messages.append(String(describing: error)) }
    }
    /// Lists the changed folders and reads only new or moved ones completely.
    func reconcile(_ changes: SearchPendingChanges, in root: String, preferences: SearchPreferences, cancellation: SearchCancellation) throws -> [String] {
        var plan = SearchPendingChanges(rescans: changes.rescans)
        for changed in changes.folders {
            // A folder that is gone, renamed or not in the index yet is settled by listing the one above it.
            var folder = changed
            while folder != root, try !SearchPaths.isPhysicalFolder(folder) || !store.containsFolder(folder) {
                plan.rescans.insert(folder)
                folder = SearchPaths.parent(folder)
            }
            plan.folders.insert(folder)
        }
        plan.prune()
        var issues: [String] = []
        for folder in plan.folders.sorted() {
            if cancellation.isCancelled { return [] }
            let generation = UUID().uuidString
            let report = try scan(root, folder: folder, generation: generation, preferences: preferences, cancellation: cancellation) {
                try plan.rescans.contains($0) || !self.store.containsFolder($0)
            }
            if cancellation.isCancelled || !report.reconcilable {
                try store.finishScan(root: root, generation: generation, complete: false)
            } else {
                try store.finishListing(of: folder, root: root, generation: generation, descended: report.descended, unreadable: report.unreadable)
            }
            if cancellation.isCancelled { return [] }
            issues += report.issues
            if !report.available {
                try store.markRoot(root, count: 0, issue: report.issues.first, available: false, completed: false)
                return unreported(issues, from: root, partial: true)
            }
        }
        let old = try store.rootsReport().first { $0.path == root }
        try store.markRoot(root, count: old?.count ?? 0, issue: issues.first ?? old?.issue, available: true, completed: false)
        return unreported(issues, from: root, partial: true)
    }
    private func scan(_ root: String, folder: String, generation: String, preferences: SearchPreferences, cancellation: SearchCancellation,
                      descend: ((String) throws -> Bool)? = nil) throws -> SearchFileScanner.Report {
        var publishedAt = ProcessInfo.processInfo.systemUptime
        do {
            return try SearchFileScanner.scan(root: URL(fileURLWithPath: root), scope: URL(fileURLWithPath: folder), preferences: preferences,
                                              cancellation: cancellation, excludingPaths: [store.directory.path], descend: descend) { items in
                if cancellation.isCancelled { throw CancellationError() }
                try self.store.upsert(items, root: root, generation: generation)
                let now = ProcessInfo.processInfo.systemUptime
                if now - publishedAt >= 0.5 { publishedAt = now; self.onChange(true, nil) }
            }
        } catch {
            try? store.finishScan(root: root, generation: generation, complete: false)
            throw error
        }
    }
}
