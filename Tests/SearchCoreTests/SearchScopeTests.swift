import XCTest
@testable import SearchCore

final class SearchScopeTests: XCTestCase {
    private func store() throws -> SearchStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-scope-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try SearchStore(directory: url)
    }

    func testTypeIsAppliedBeforeTheDatabaseCandidateBudgetAndDisplayLimit() throws {
        let db = try store()
        let apps = (0..<20_005).map { SearchItem(path: "/Applications/Report-\($0).app", name: "Report", kind: .application) }
        try db.replaceApplications(apps, complete: true)
        let target = SearchItem(path: "/sample/Report draft.txt", name: "Report draft.txt", kind: .file)
        let folder = SearchItem(path: "/sample/Report directory", name: "Report directory", kind: .folder)
        try db.upsert([target, folder], root: "/sample", generation: "fixture")
        try db.markRoot("/sample", count: 2, issue: nil, available: true, completed: true)
        let all = try db.query("report", limit: 1)
        XCTAssertTrue(all.limited)
        XCTAssertEqual(all.hasMoreResults, true)
        XCTAssertEqual(all.items.first?.kind, .application)

        let files = try db.query("report", limit: 1, scope: .files)
        XCTAssertEqual(files.items.map(\.path), [target.path])
        XCTAssertTrue(files.complete)
        XCTAssertFalse(files.limited)
        XCTAssertNil(files.hasMoreResults)
        XCTAssertEqual(try db.query("", limit: 1, scope: .folders).items.map(\.path), [folder.path])
        XCTAssertEqual(try db.query("report", scope: .folders).items.map(\.path), [folder.path])
        XCTAssertEqual(try db.query("", limit: 5, scope: .applications).hasMoreResults, true)
    }

    func testRecentAndFavoritesReflectSavedChoicesAndRespectAvailableRoots() throws {
        let db = try store(), root = "/sample"
        let a = SearchItem(path: root + "/Alpha", name: "Alpha", kind: .file)
        let b = SearchItem(path: root + "/Beta", name: "Beta", kind: .folder)
        try db.upsert([a, b], root: root, generation: "fixture")
        try db.markRoot(root, count: 2, issue: nil, available: true, completed: true)
        try db.replaceApplications([], complete: true)
        try db.setFavorite(true, for: a.path)
        try db.recordOpen(a.path)
        try db.recordOpen(b.path)
        XCTAssertEqual(try db.query("", scope: .recent).items.map(\.path), [b.path, a.path])
        XCTAssertEqual(try db.query("alpha", scope: .recent).items.map(\.path), [a.path])
        XCTAssertEqual(try db.query("", scope: .favorites).items.map(\.path), [a.path])
        XCTAssertTrue(try db.query("Beta", scope: .favorites).items.isEmpty)
        try db.clearHistory()
        XCTAssertTrue(try db.query("", scope: .recent).items.isEmpty)
        XCTAssertEqual(try db.query("", scope: .favorites).items.map(\.path), [a.path])
        try db.markRoot(root, count: 2, issue: "Offline", available: false, completed: false)
        XCTAssertTrue(try db.query("", scope: .favorites).items.isEmpty)
        XCTAssertFalse(try db.query("", scope: .favorites).complete)
        XCTAssertTrue(try db.query("", scope: .applications).complete)
    }
}
