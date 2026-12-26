@testable import CleanKit
@testable import SpaceFeature
import NativeFeatureAPI
import ThermoL10n
import XCTest

/// Files go while Space Lens is open: from another feature, or from this page during a measurement.
@MainActor final class SpaceRemovalElsewhereTests: XCTestCase {
    private var root = ""
    private var cache: URL { URL(fileURLWithPath: root + "/cache.json") }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath().path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(atPath: root) }

    private func tree(_ names: [String: Int64], other: Int64 = 5) -> SpaceTree {
        func entry(_ path: String, _ bytes: Int64, dir: Bool = false) -> SpaceEntry {
            .init(path: path, name: (path as NSString).lastPathComponent, isDir: dir, bytes: bytes, files: 1, sizeState: .complete)
        }
        let children = names.map { entry(root + "/" + $0.key, $0.value) }.sorted { $0.bytes > $1.bytes }
        let top = entry(root, names.values.reduce(other, +), dir: true)
        return .init(root: root, scanned: Date(), folders: [root: .init(entry: top, children: children, otherBytes: other, otherCount: 1)],
                     large: [], unreadable: [], complete: true, duration: 0, language: L10n.current.rawValue, sizeVersion: 1, cancelled: false)
    }
    private func model(background: Int64 = 2 << 20, measure: @escaping @Sendable (String, ScanCancellation, ((SpaceLens.Progress) -> Void)?) -> SpaceTree = { SpaceLens.scan($0, cancellation: $1, progress: $2) }) -> SpaceLensModel {
        SpaceLensModel(services: FixtureSpaceServices(), root: root, cache: cache, backgroundCacheBytes: background, measure: measure)
    }

    func testCleanupElsewhereLeavesTheOpenTree() async throws {
        SpaceLens.save(tree(["gone": 100, "kept": 10]), to: cache)
        let model = model()
        XCTAssertEqual(model.folder?.entry.bytes, 115)
        SpaceLens.invalidateCache(at: cache)
        NotificationCenter.default.post(name: SpaceLens.itemsRemoved, object: SpaceLens.Removal(paths: [root + "/gone"], exact: true))
        for _ in 0..<200 where model.folder?.entry.bytes != 15 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.folder?.children.map(\.name), ["kept"]); XCTAssertEqual(model.folder?.entry.bytes, 15)
        XCTAssertFalse(model.outdated)
        await model.work.finish()
        XCTAssertEqual(SpaceLens.cached(root: root, from: cache)?.folder(root)?.entry.bytes, 15)
    }

    func testARemovalTheTreeCannotSubtractMarksItOutOfDateUntilMeasuredAgain() async throws {
        let saved = tree(["kept": 10])
        SpaceLens.save(saved, to: cache)
        let model = model(measure: { _, _, _ in saved })
        model.removedElsewhere(.init(paths: ["/unrelated/file"], exact: true))
        await model.work.finish(); XCTAssertFalse(model.outdated)
        model.removedElsewhere(.init(paths: [root + "/small"], exact: true))
        await model.work.finish()
        XCTAssertTrue(model.outdated); XCTAssertEqual(model.folder?.entry.bytes, 15)
        XCTAssertNil(SpaceLens.cached(root: root, from: cache), "an out-of-date tree must not come back after a restart")
        model.scan(); await model.work.finish()
        XCTAssertFalse(model.outdated); XCTAssertNotNil(SpaceLens.cached(root: root, from: cache))
    }

    func testAnItemTrashedBeforeTheWalkReachedItIsNotSubtractedAgain() async throws {
        let fresh = tree(["kept": 10]), began = expectation(description: "walk"), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        SpaceLens.save(tree(["gone": 100, "late": 40, "kept": 10]), to: cache)
        let counted = tree(["late": 40, "kept": 10])
        for (measured, expected) in [(fresh, Int64(15)), (counted, 15)] {
            let entered = measured.lists(root + "/late") ? expectation(description: "second walk") : began
            let model = model(measure: { _, _, _ in entered.fulfill(); _ = release.wait(timeout: .now() + 5); return measured })
            model.scan(); await fulfillment(of: [entered], timeout: 2)
            var result = CleanResult(id: "manual", trashed: true); result.removed = [root + "/gone", root + "/late"]
            model.afterTrash(result)
            release.signal(); await model.work.finish()
            XCTAssertEqual(model.tree?.complete, true)
            XCTAssertEqual(model.folder?.entry.bytes, expected); XCTAssertEqual(model.folder?.otherBytes, 5)
        }
    }

    func testALargeSavedTreeLoadsInTheBackgroundInsteadOfMeasuring() async throws {
        SpaceLens.save(tree(["kept": 10]), to: cache)
        let model = model(background: 0, measure: { _, _, _ in XCTFail("the saved tree answers"); fatalError() })
        XCTAssertNil(model.tree); XCTAssertTrue(model.loadingSaved)
        model.show(.browse); XCTAssertFalse(model.scanning)
        await model.work.finish()
        XCTAssertEqual(model.folder?.entry.bytes, 15); XCTAssertFalse(model.loadingSaved)
    }

    func testARestoreDuringTheBackgroundLoadMeasuresInstead() async throws {
        SpaceLens.save(tree(["old": 100]), to: cache)
        let fresh = tree(["restored": 20]), model = model(background: 0, measure: { _, _, _ in fresh })
        model.invalidateAfterRestore([root]); model.show(.browse)
        await model.work.finish()
        XCTAssertEqual(model.folder?.children.map(\.name), ["restored"])
    }
}
