import HotkeyCore
import ThermoUI
import XCTest
import Carbon
import SearchCore
@testable import SearchFeature

@MainActor final class LocalSearchTests: XCTestCase {
    func testSlowOldQueryCannotReplaceNewResultsOrBeOpened() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-search-ui-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let model = LocalSearchModel(directory: directory) { term, _, _, _ in
            if term == "old" { entered.signal(); _ = release.wait(timeout: .now() + 3) }
            return SearchResponse(query: term, items: [SearchItem(path: "/" + term, name: term, kind: .file)])
        }
        model.query = "old"
        let didEnter = await Task.detached { Self.admitted(entered) }.value
        XCTAssertTrue(didEnter)
        model.query = "new"
        XCTAssertNil(model.selected)
        for _ in 0..<100 where model.response.query != "new" { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.response.query, "new")
        XCTAssertEqual(model.selected?.name, "new")
        release.signal()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(model.response.query, "new")
        model.stop()
    }
    func testSelectionStaysOnIdentityAfterResultsReorder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-search-ui-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = LocalSearchModel(directory: directory) { term, _, _, _ in
            let a = SearchItem(path: "/a", name: "A", kind: .file), b = SearchItem(path: "/b", name: "B", kind: .file)
            return SearchResponse(query: term, items: term == "a" ? [a, b] : [b, a])
        }
        model.query = "a"
        for _ in 0..<100 where model.response.query != "a" { try await Task.sleep(nanoseconds: 10_000_000) }
        model.select("/a"); model.query = "b"
        for _ in 0..<100 where model.response.query != "b" { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.selected?.path, "/a")
        model.stop()
    }
    func testNewQueryFollowsTheBestMatchWhenTheUserDidNotPickTheOldResult() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let prefix = SearchItem(path: "/report-draft", name: "report draft", kind: .file)
        let exact = SearchItem(path: "/report", name: "report", kind: .file)
        let model = LocalSearchModel(directory: root) { term, _, _, _ in
            SearchResponse(query: term, items: term == "rep" ? [prefix, exact] : [exact, prefix])
        }
        model.query = "rep"
        for _ in 0..<100 where model.searching { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.selected?.path, prefix.path)
        model.query = "report"
        for _ in 0..<100 where model.searching { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.selected?.path, exact.path)
        model.stop()
        await model.finishStopping()
    }
    func testRefreshingSameQueryPreservesKeyboardSelectionMadeWhilePending() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let results = ["a", "b"].map { SearchItem(path: "/" + $0, name: $0, kind: .file) }
        let model = LocalSearchModel(directory: root) { term, _, _, _ in SearchResponse(query: term, items: results) }
        model.query = "files"
        for _ in 0..<100 where model.searching { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.selected?.name, "a")
        model.submit()
        model.move(1)
        XCTAssertEqual(model.selected?.name, "b")
        for _ in 0..<100 where model.searching { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.selected?.name, "b")
        model.stop()
        await model.finishStopping()
    }
    func testPastedPathSelectsUnindexedFileAndClearsStaleActions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-path-ui-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("说明 report.pdf")
        try Data().write(to: file)
        let model = LocalSearchModel(directory: directory.appendingPathComponent("db"))
        model.query = file.path
        for _ in 0..<100 where model.response.query != file.path { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.selected?.name, file.lastPathComponent)
        XCTAssertEqual(model.directPath, SearchDirectPath.path(from: file.path))
        XCTAssertTrue(model.canOpenInPreview)
        model.query = directory.appendingPathComponent("missing.pdf").path
        XCTAssertNil(model.selected)
        XCTAssertTrue(model.visibleItems.isEmpty)
        XCTAssertFalse(model.canOpenInPreview)
        for _ in 0..<100 where model.response.query != model.query { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotNil(model.directPath)
        XCTAssertTrue(model.response.items.isEmpty)
        for (name, kind, expected) in [("image.png", SearchItemKind.file, true), ("movie.mp4", .file, false), ("notes.md", .file, false), ("folder.pdf", .folder, false), ("Preview.app", .application, false)] {
            XCTAssertEqual(model.canOpenInPreview(SearchItem(path: "/tmp/" + name, name: name, kind: kind)), expected)
        }
        model.stop()
    }
    func testSearchShortcutConflictPreservesPreviousLeaseAndSuppressesRepeat() throws {
        let defaults=UserDefaults(suiteName:"thermo-search-shortcut-test-"+UUID().uuidString)!
        let backend = Backend(); var calls = 0
        let model = LocalSearchShortcut(backend:backend,defaults:defaults) {calls += 1}
        let first = CleanScreenKeyBinding(keyCode: 49, modifiers: UInt32(optionKey), keyLabel: "Space")
        XCTAssertTrue(first.validForSearch); XCTAssertFalse(first.valid)
        model.apply(first, persist: false)
        backend.callback?(true); backend.callback?(true); backend.callback?(false); backend.callback?(true)
        XCTAssertEqual(calls, 2)
        backend.fail = true
        model.apply(.init(keyCode: 3, modifiers: UInt32(cmdKey), keyLabel: "F"), persist: false)
        XCTAssertEqual(model.binding, first); XCTAssertNotNil(model.issue); XCTAssertFalse(backend.lease.released)
        model.shutdown(); XCTAssertTrue(backend.lease.released)
    }
    func testSpotlightTakeoverRestoresWhenLeavingCommandSpace() throws {
        let name="thermo-search-spotlight-test-"+UUID().uuidString
        let isolated=UserDefaults(suiteName:name)!
        defer{isolated.removePersistentDomain(forName:name)}
        let backend = Backend(); var spotlightOn = true, backup = false
        var holder: SpotlightShortcut.Holder?
        let spotlight = SpotlightShortcut(commandSpaceTaken: { spotlightOn },
                                          release: { backup = true; spotlightOn = false },
                                          restore: { if backup { spotlightOn = true; backup = false } },
                                          released: { backup }, otherHolder: { holder })
        let model = LocalSearchShortcut(backend: backend, spotlight: spotlight, defaults:isolated, action: {}, record: { _ in })
        model.apply(LocalSearchShortcut.optionSpace, persist: false)
        model.takeOverSpotlight()
        XCTAssertEqual(model.binding, LocalSearchShortcut.commandSpace); XCTAssertFalse(spotlightOn); XCTAssertTrue(model.spotlightReleased)
        model.apply(.init(keyCode: 3, modifiers: UInt32(cmdKey), keyLabel: "F"), persist: false)
        XCTAssertTrue(spotlightOn); XCTAssertFalse(model.spotlightReleased)
        model.takeOverSpotlight(); model.giveBackToSpotlight()
        XCTAssertTrue(spotlightOn); XCTAssertEqual(model.binding, LocalSearchShortcut.optionSpace)
        backend.fail = true; model.takeOverSpotlight()
        XCTAssertTrue(spotlightOn); XCTAssertFalse(backup); XCTAssertEqual(model.binding, LocalSearchShortcut.optionSpace); XCTAssertNotNil(model.issue)
        // A known holder is reported before Spotlight is touched.
        backend.fail = false; holder = .init(name: "Raycast", app: URL(fileURLWithPath: "/Applications/Raycast.app"))
        model.takeOverSpotlight()
        XCTAssertTrue(spotlightOn); XCTAssertEqual(model.commandSpaceHolder, holder); XCTAssertEqual(model.binding, LocalSearchShortcut.optionSpace)
    }
    private final class Lease: CleanScreenHotkeyLease {
        var released = false
        func release() throws { released = true }
    }
    nonisolated private static func admitted(_ semaphore: DispatchSemaphore) -> Bool { semaphore.wait(timeout: .now() + 2) == .success }
    private final class Backend: CleanScreenHotkeyBackend {
        let lease = Lease()
        var fail = false
        var callback: ((Bool) -> Void)?
        func register(_ binding: CleanScreenKeyBinding, event: @escaping (Bool) -> Void) throws -> CleanScreenHotkeyLease {
            if fail { throw NSError(domain: "shortcut-test", code: 1) }
            callback = event; return lease
        }
    }
    func testDefaultFoldersAreAddedOnceAndOnlyForUsersWithoutFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("search-defaults-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        for name in ["Desktop", "Documents"] { try FileManager.default.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "search-defaults-" + UUID().uuidString))
        let model = LocalSearchModel(directory: root.appendingPathComponent("db"))
        model.applyDefaultFoldersOnce(defaults: defaults, home: home.path)
        // Downloads does not exist here, so only the two real folders are added.
        XCTAssertEqual(model.preferences.roots.map { ($0 as NSString).lastPathComponent }, ["Desktop", "Documents"])
        // Removed later: never re-added.
        var none = model.preferences; none.roots = []; model.configure(none)
        model.applyDefaultFoldersOnce(defaults: defaults, home: home.path)
        XCTAssertTrue(model.preferences.roots.isEmpty)
        // Someone who already chose folders keeps exactly those.
        let chosen = LocalSearchModel(directory: root.appendingPathComponent("db2"))
        var mine = chosen.preferences; mine.roots = [home.appendingPathComponent("Documents").path]; chosen.configure(mine)
        let fresh = try XCTUnwrap(UserDefaults(suiteName: "search-defaults-" + UUID().uuidString))
        chosen.applyDefaultFoldersOnce(defaults: fresh, home: home.path)
        XCTAssertEqual(chosen.preferences.roots, mine.roots)
    }

    func testReturnBeforeResultsOpensThemOnceTheyArriveButNeverAfterAnEditOrHide() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("thermo-search-return-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:root)}
        for name in ["one","two"] {try Data().write(to:root.appendingPathComponent(name))}
        var opened:[String]=[]
        let model=LocalSearchModel(directory:root.appendingPathComponent("index"),launch:{url,_,_,_ in opened.append(url.lastPathComponent)},executeQuery:{term,_,_,_ in
            Thread.sleep(forTimeInterval:0.05)
            return .init(query:term,items:[SearchItem(path:root.appendingPathComponent(term).path,name:term,kind:.file)])
        })
        func settle() async throws {for _ in 0..<200 where model.searching {try await Task.sleep(nanoseconds:10_000_000)}}
        model.query="one";model.openSelected();XCTAssertEqual(opened,[])
        // An index update repeats the same query; the request still stands.
        model.submit();try await settle();XCTAssertEqual(opened,["one"])
        model.submit();try await settle();XCTAssertEqual(opened,["one"],"one press opens once")
        model.query="two";model.openSelected();model.query="one";try await settle();XCTAssertEqual(opened,["one"])
        model.query="two";model.openSelected();model.selectScope(.files);try await settle();XCTAssertEqual(opened,["one"])
        model.query="one";model.openSelected();model.cancelPendingOpen();try await settle();XCTAssertEqual(opened,["one"])
        model.query="two";model.openSelected();model.stop();await model.finishStopping();XCTAssertEqual(opened,["one"])
    }

    func testLateOpenFailureCannotMutateOrReopenARetiredSearch() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("thermo-search-open-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:root)}
        let file=root.appendingPathComponent("owned.txt");try Data("owned".utf8).write(to:file)
        let item=SearchItem(path:file.path,name:file.lastPathComponent,kind:.file)
        var completion:LocalSearchModel.OpenCompletion?
        let model=LocalSearchModel(directory:root.appendingPathComponent("index"),launch:{_,_,_,callback in completion=callback},executeQuery:{term,_,_,_ in .init(query:term,items:[item])})
        model.query="owned"
        for _ in 0..<100 where model.selected == nil {try await Task.sleep(nanoseconds:10_000_000)}
        model.open(item);let callback=try XCTUnwrap(completion)
        model.stop();await model.finishStopping()
        callback(nil,NSError(domain:"owned-launch-failure",code:1))
        try await Task.sleep(nanoseconds:20_000_000)
        XCTAssertNil(model.error);XCTAssertNil(model.panel);XCTAssertNil(model.store)
        XCTAssertEqual(try Data(contentsOf:file),Data("owned".utf8))
    }

}
