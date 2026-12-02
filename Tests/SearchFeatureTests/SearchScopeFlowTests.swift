import XCTest
import SearchCore
@testable import SearchFeature

@MainActor final class SearchScopeFlowTests: XCTestCase {
    private func wait(_ model: LocalSearchModel) async throws {
        for _ in 0..<450 where model.searching { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(model.searching)
    }

    func testOlderScopeCannotPublishForTheSameQuery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-scope-race-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let started = expectation(description: "file query entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let model = LocalSearchModel(directory: root, executeQuery: { term, scope, _, _ in
            if scope == .files { started.fulfill(); _ = release.wait(timeout: .now() + 3) }
            let kind: SearchItemKind = scope == .folders ? .folder : .file
            return SearchResponse(query: term, items: [.init(path: "/sample/" + kind.rawValue, name: "Report", kind: kind)])
        })
        model.query = "report"
        model.selectScope(.files)
        await fulfillment(of: [started], timeout: 2)
        model.selectScope(.folders)
        try await wait(model)
        release.signal()
        for _ in 0..<150 where model.activeQueries != 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(model.visibleItems.map(\.kind), [.folder])
        XCTAssertEqual(model.selected?.kind, .folder)
    }

    func testArrowNavigationExtendsResultsAndChangingScopeDropsStaleActions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-scope-flow-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LocalSearchModel(directory: root)
        let db = try XCTUnwrap(model.store)
        let files = (0..<205).map { SearchItem(path: "/sample/report-\($0).txt", name: "report-\($0).txt", kind: .file) }
        let folder = SearchItem(path: "/sample/report archive", name: "report archive", kind: .folder)
        try db.upsert(files + [folder], root: "/sample", generation: "fixture")
        try db.markRoot("/sample", count: 206, issue: nil, available: true, completed: true)
        model.query = "report"
        model.selectScope(.files)
        try await wait(model)
        XCTAssertEqual(model.visibleItems.count, 50)
        model.select(try XCTUnwrap(model.visibleItems.last?.id))
        model.move(1)
        try await wait(model)
        XCTAssertEqual(model.visibleItems.count, 100)
        XCTAssertEqual(model.selected?.id, model.visibleItems[50].id)
        model.showMoreResults()
        try await wait(model)
        model.showMoreResults()
        try await wait(model)
        XCTAssertEqual(model.visibleItems.count, 200)
        XCTAssertEqual(model.response.hasMoreResults, true)
        XCTAssertFalse(model.canShowMore)
        model.selectScope(.folders)
        XCTAssertNil(model.selected)
        XCTAssertTrue(model.visibleItems.isEmpty)
        try await wait(model)
        XCTAssertEqual(model.selected?.path, folder.path)
        XCTAssertEqual(model.resultLimit, 50)
        model.selectScope(.favorites)
        try await wait(model)
        XCTAssertTrue(model.visibleItems.isEmpty)
        XCTAssertNil(model.selected)
    }
}
