import XCTest
@testable import SearchCore

final class SearchIndexerTests: XCTestCase {
    func testExternalRenameAndDeletionReconcileWithoutSearchTimeWalks() async throws {
        let base = URL(fileURLWithPath: SearchPaths.canonical(FileManager.default.temporaryDirectory.appendingPathComponent("thermo-search-watch-test-" + UUID().uuidString).path))
        let files = base.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let store = try SearchStore(directory: base.appendingPathComponent("index"))
        var preferences = SearchPreferences(); preferences.roots = [files.path]; try store.savePreferences(preferences)
        let indexer = SearchIndexer(store: store)
        defer { indexer.stop(); try? FileManager.default.removeItem(at: base) }
        indexer.start()
        try await eventually { try store.rootsReport().first?.indexedAt ?? 0 > 0 }
        let before = files.appendingPathComponent("before-g7e.txt"), after = files.appendingPathComponent("after-b4d.txt")
        try process("/usr/bin/touch", [before.path])
        try await eventually { try store.query("before-g7e").items.contains { $0.path == before.path } }
        try process("/bin/mv", [before.path, after.path])
        try await eventually {
            let old = try store.query("before-g7e").items
            let new = try store.query("after-b4d").items
            return old.isEmpty && new.contains { $0.path == after.path }
        }
        try process("/bin/rm", [after.path])
        try await eventually { try store.query("after-b4d").items.isEmpty }
    }
    func testIndexDoesNotIndexItsOwnDatabaseAndExclusionsAreReconciled() throws {
        let base = URL(fileURLWithPath: SearchPaths.canonical(FileManager.default.temporaryDirectory.appendingPathComponent("thermo-search-self-test-" + UUID().uuidString).path))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let index = base.appendingPathComponent("private-index")
        let store = try SearchStore(directory: index)
        try Data().write(to: base.appendingPathComponent("keep.txt"))
        var items: [SearchItem] = []
        let report = try SearchFileScanner.scan(root: base, preferences: SearchPreferences(), cancellation: SearchCancellation(), excludingPaths: [index.path]) { items += $0 }
        XCTAssertTrue(report.complete)
        XCTAssertEqual(items.map(\.name), ["keep.txt"])
        var prefs = SearchPreferences(); prefs.roots = [base.path]; try store.savePreferences(prefs)
        try store.upsert(items, root: base.path, generation: "old")
        prefs.excludedPatterns.append("keep.txt"); items = []
        _ = try SearchFileScanner.scan(root: base, preferences: prefs, cancellation: SearchCancellation(), excludingPaths: [index.path]) { items += $0 }
        try store.upsert(items, root: base.path, generation: "new")
        try store.finishScan(root: base.path, generation: "new", complete: true)
        XCTAssertTrue(try store.query("keep").items.isEmpty)
    }
    func testRestartReconcilesChangesWhileWatcherWasStopped() throws {
        let base = URL(fileURLWithPath: SearchPaths.canonical(FileManager.default.temporaryDirectory.appendingPathComponent("thermo-search-restart-test-" + UUID().uuidString).path))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let database = base.appendingPathComponent("db"), files = base.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let old = files.appendingPathComponent("old.txt"), new = files.appendingPathComponent("new.txt")
        try Data().write(to: old)
        let store = try SearchStore(directory: database)
        var prefs = SearchPreferences(); prefs.roots = [files.path]; try store.savePreferences(prefs)
        func scan(_ generation: String, _ store: SearchStore) throws {
            let report = try SearchFileScanner.scan(root: files, preferences: prefs, cancellation: SearchCancellation()) { try store.upsert($0, root: files.path, generation: generation) }
            try store.finishScan(root: files.path, generation: generation, complete: report.complete)
        }
        try scan("before", store)
        try FileManager.default.moveItem(at: old, to: new)
        let reopened = try SearchStore(directory: database)
        try scan("after", reopened)
        XCTAssertTrue(try reopened.query("old.txt").items.isEmpty)
        XCTAssertEqual(try reopened.query("new.txt").items.first?.path, new.path)
    }
    private func fixture(_ files: [String]) throws -> (root: URL, store: SearchStore) {
        let base = URL(fileURLWithPath: SearchPaths.canonical(FileManager.default.temporaryDirectory.appendingPathComponent("thermo-search-changes-" + UUID().uuidString).path))
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("files")
        for file in files { try create(file, in: root) }
        let store = try SearchStore(directory: base.appendingPathComponent("db"))
        var preferences = SearchPreferences(); preferences.roots = [root.path]; try store.savePreferences(preferences)
        let report = try SearchFileScanner.scan(root: root, preferences: preferences, cancellation: SearchCancellation()) { try store.upsert($0, root: root.path, generation: "initial") }
        try store.finishScan(root: root.path, generation: "initial", complete: report.reconcilable)
        try store.markRoot(root.path, count: report.count, issue: nil, available: true, completed: true)
        return (root, store)
    }
    private func create(_ file: String, in root: URL) throws {
        let url = root.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }
    private func filter(_ root: URL, _ change: (inout SearchPreferences) -> Void = { _ in }) -> SearchPathFilter {
        var preferences = SearchPreferences(); change(&preferences)
        return SearchPathFilter(root: root.path, preferences: preferences, excluding: root.path + "/index")
    }
    /// Applies events the way the indexer does, without waiting for the system to deliver them.
    private func apply(_ changes: [(String, folder: Bool)], root: URL, store: SearchStore) throws {
        var pending = SearchPendingChanges()
        let filter = filter(root)
        for (path, folder) in changes { pending.record(SearchFileChange(path: root.appendingPathComponent(path).path, directory: folder, recursive: folder), filter: filter) }
        _ = try SearchIndexer(store: store).reconcile(pending, in: root.path, preferences: store.preferences(), cancellation: SearchCancellation())
    }
    private func names(_ store: SearchStore, _ scope: SearchScope = .files) throws -> [String] { try store.query("", limit: 200, scope: scope).items.map(\.name).sorted() }

    func testAChangeInsideTheRootDoesNotReadUnchangedFolders() throws {
        let (root, store) = try fixture(["old.txt", "sub/inner.txt"])
        // Added behind the index's back: a pass that read "sub" again would find it.
        try create("sub/unreported.txt", in: root); try create("new.txt", in: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("old.txt"))
        try apply([("new.txt", folder: false), ("old.txt", folder: false)], root: root, store: store)
        XCTAssertEqual(try names(store), ["inner.txt", "new.txt"])
        try apply([("sub/unreported.txt", folder: false)], root: root, store: store)
        XCTAssertEqual(try names(store), ["inner.txt", "new.txt", "unreported.txt"])
    }
    func testFolderCreationRenameRemovalAndReplacementKeepTheSubtreeRight() throws {
        let (root, store) = try fixture(["a/deep/one.txt", "a b/two.txt"]), fm = FileManager.default
        try fm.moveItem(at: root.appendingPathComponent("a"), to: root.appendingPathComponent("moved"))
        try apply([("a", folder: true), ("moved", folder: true)], root: root, store: store)
        XCTAssertEqual(try names(store), ["one.txt", "two.txt"])
        XCTAssertEqual(try store.query("one.txt").items.first?.path, root.path + "/moved/deep/one.txt")
        XCTAssertEqual(try names(store, .folders), ["a b", "deep", "moved"])
        // Only the case changed, which still resolves under the old name on most volumes.
        try fm.moveItem(at: root.appendingPathComponent("moved"), to: root.appendingPathComponent("Moved"))
        try apply([("moved/deep", folder: false)], root: root, store: store)
        XCTAssertEqual(try names(store, .folders), ["Moved", "a b", "deep"])
        XCTAssertEqual(try store.query("one.txt").items.map(\.path), [root.path + "/Moved/deep/one.txt"])
        // An event below a folder that is gone settles at the nearest one that remains.
        try fm.removeItem(at: root.appendingPathComponent("Moved"))
        try apply([("Moved/deep/one.txt", folder: false)], root: root, store: store)
        XCTAssertEqual(try names(store), ["two.txt"]); XCTAssertEqual(try names(store, .folders), ["a b"])
        // A folder replaced by a link is not followed.
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside")
        try create("secret.txt", in: outside)
        try fm.removeItem(at: root.appendingPathComponent("a b"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("a b"), withDestinationURL: outside)
        try apply([("a b/two.txt", folder: false)], root: root, store: store)
        XCTAssertEqual(try names(store), ["a b"]); XCTAssertEqual(try names(store, .folders), [])
    }
    func testAMissingRootRemovesNothing() throws {
        let (root, store) = try fixture(["sub/one.txt"])
        try FileManager.default.moveItem(at: root, to: root.deletingLastPathComponent().appendingPathComponent("offline"))
        try apply([("sub/one.txt", folder: false), ("sub", folder: true)], root: root, store: store)
        XCTAssertEqual(try store.rootsReport().first?.available, false)
        XCTAssertEqual(try store.rootsReport().first?.count, 2)
    }
    func testIgnoreFileChangesReachFilesBelow() throws {
        let (root, store) = try fixture(["project/a/keep.txt", "project/a/noise.log"])
        try Data("*.log\n".utf8).write(to: root.appendingPathComponent("project/.gitignore"))
        try apply([("project/.gitignore", folder: false)], root: root, store: store)
        XCTAssertEqual(try names(store), ["keep.txt"])
        try FileManager.default.removeItem(at: root.appendingPathComponent("project/.gitignore"))
        try apply([("project/.gitignore", folder: false)], root: root, store: store)
        XCTAssertEqual(try names(store), ["keep.txt", "noise.log"])
    }
    func testExcludedAndHiddenChurnIsDroppedAndOverflowCollapsesToParents() throws {
        let (root, _) = try fixture(["src/main.txt"])
        var pending = SearchPendingChanges(), rules = filter(root)
        func record(_ path: String, folder: Bool = false) { pending.record(SearchFileChange(path: root.appendingPathComponent(path).path, directory: folder, recursive: folder), filter: rules) }
        for i in 0..<2000 { record("web/node_modules/p\(i)/index.js"); record(".git/objects/\(i)"); record("DerivedData/\(i)", folder: true); record("index/index.sqlite-wal"); record(".DS_Store") }
        record("draft.tmp")
        XCTAssertTrue(pending.isEmpty)
        record("Tool.app/Contents/MacOS/tool")
        XCTAssertEqual(pending.folders, [root.path]); XCTAssertTrue(pending.rescans.isEmpty)
        // An ignore file can bring back a name the settings exclude.
        try Data("!draft.tmp\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        pending = SearchPendingChanges(); rules = filter(root)
        record("draft.tmp"); XCTAssertEqual(pending.folders, [root.path])
        pending = SearchPendingChanges(); rules = filter(root) { $0.includeHiddenFiles = true }
        record(".config/app.txt"); XCTAssertEqual(pending.folders, [root.path + "/.config"])

        pending = SearchPendingChanges(); rules = filter(root)
        for i in 0..<600 { record("src/lib/m\(i)/file.txt") }
        record("docs/readme.txt")
        pending.collapse(limit: 512, roots: [root.path])
        XCTAssertEqual(pending.rescans, [root.path + "/src/lib"])
        XCTAssertEqual(pending.folders, [root.path + "/src", root.path + "/docs"])
        for i in 0..<600 { record("top\(i)/file.txt") }
        pending.collapse(limit: 512, roots: [root.path])
        XCTAssertEqual(pending.rescans, [root.path]); XCTAssertTrue(pending.folders.isEmpty)
    }
    func testAPersistingIssueIsReportedOnceUntilRefreshedByTheUser() async throws {
        let (root, store) = try fixture(["kept.txt", "locked/inner.txt"])
        let locked = root.appendingPathComponent("locked").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        try XCTSkipIf(FileManager.default.isReadableFile(atPath: locked), "Permissions do not apply to this user")
        let log = Reports()
        let indexer = SearchIndexer(store: store) { busy, issue in log.add(busy, issue) }
        defer { indexer.stop() }
        func passes(_ count: Int) async throws { try await eventually { log.finished >= count } }
        indexer.start(); try await passes(1)
        XCTAssertEqual(log.count(locked), 1)
        indexer.refresh(); try await passes(2)
        XCTAssertEqual(log.count(locked), 1)
        indexer.refresh(userInitiated: true); try await passes(3)
        XCTAssertEqual(log.count(locked), 2)
    }
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var issues: [String] = [], done = 0
        func add(_ busy: Bool, _ issue: String?) { lock.lock(); if let issue { issues.append(issue) }; if !busy { done += 1 }; lock.unlock() }
        var finished: Int { lock.lock(); defer { lock.unlock() }; return done }
        func count(_ text: String) -> Int { lock.lock(); defer { lock.unlock() }; return issues.filter { $0.contains(text) }.count }
    }
    private func process(_ executable: String, _ arguments: [String]) throws {
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
    }
    private func eventually(_ predicate: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if try predicate() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("Filesystem changes did not reconcile within 15 seconds")
    }
}
