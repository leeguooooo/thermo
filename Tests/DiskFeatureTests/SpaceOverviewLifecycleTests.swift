import XCTest
@testable import CleanKit
@testable import DiskFeature
import ThermoL10n

final class SpaceOverviewLifecycleTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var saved: [String] = []
        func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
        func save(_ id: String) { lock.lock(); saved.append(id); lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        var writes: [String] { lock.lock(); defer { lock.unlock() }; return saved }
    }

    @MainActor
    func testCleanupInvalidationWaitsForOldWorkerAndOnlySavesTheRequestedReplacement() async throws {
        let calls = Calls()
        let began = expectation(description: "old measurement held")
        let restarted = expectation(description: "replacement started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let model = SpaceOverviewModel(cached: nil, diskSpace: nil, read: { token, publish in
            let n = calls.next()
            let entry = SpaceOverview.Entry(id: "run-\(n)", title: "Fixture", bytes: Int64(n), children: [], complete: true)
            publish?(entry)
            if n == 1 {
                began.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            } else { restarted.fulfill() }
            var overview = SpaceOverview(capacity: 100, free: 10, purgeable: 0, entries: [entry], duration: 1)
            overview.cancelled = token.isCancelled
            overview.measuredAt = Date(); overview.language = L10n.current.rawValue; overview.sizeVersion = 1
            return overview
        }, save: { calls.save($0.entries.first?.id ?? "missing") }, readDiskSpace: { nil })
        model.measure()
        await fulfillment(of: [began], timeout: 5)
        model.invalidateAfterCleanup()
        XCTAssertTrue(model.measuring)
        XCTAssertTrue(model.stopping)
        for _ in 0..<20 { model.measure() }
        model.measureIfStale()
        XCTAssertEqual(calls.value, 1, "invalidation must not release an occupied worker")
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertTrue(calls.writes.isEmpty)
        release.signal()
        await fulfillment(of: [restarted], timeout: 5)
        for _ in 0..<100 where model.measuring { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.measuring)
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(calls.writes, ["run-2"])
        XCTAssertEqual(model.overview?.entries.first?.id, "run-2")
    }

    @MainActor func testOverviewCleanupRoutesScanTheRelevantCategory() {
        XCTAssertEqual(DiskOverviewView.cleanupRoute(for: "projects")?.category, .projects)
        XCTAssertEqual(DiskOverviewView.cleanupRoute(for: "simulator-runtimes")?.category, .xcode)
        XCTAssertEqual(DiskOverviewView.cleanupRoute(for: "homebrew")?.category, .devCaches)
        let tools = DiskOverviewView.cleanupRoute(for: "home-tools")
        XCTAssertNotNil(tools, "tool folders can be cleaned")
        XCTAssertNil(tools?.category, "tool folders mix several categories, so they open the full scan, not AI sessions alone")
        XCTAssertNil(DiskOverviewView.cleanupRoute(for: "apps"), "installed applications are not disposable cache")
        XCTAssertNil(DiskOverviewView.cleanupRoute(for: "app-data"), "active application data must not be suggested as generic garbage")
    }

    @MainActor
    func testStreamKeepsOnlyLatestCategoryAndCannotRegressAfterCompletion() {
        let model = SpaceOverviewModel(cached: nil, diskSpace: nil)
        let first = SpaceOverview.Entry(id: "apps", title: "Apps", bytes: 100, children: [], complete: false,
                                        measuredLocations: 1, totalLocations: 2)
        let done = SpaceOverview.Entry(id: "apps", title: "Apps", bytes: 200, children: [], complete: true,
                                       measuredLocations: 2, totalLocations: 2)
        model.acceptEntry(first)
        model.acceptEntry(done)
        model.acceptEntry(first)
        XCTAssertEqual(model.partial.count, 1)
        XCTAssertEqual(model.partial[0].bytes, 200)
        XCTAssertEqual(model.partial[0].complete, true)
    }

    @MainActor
    func testCapacityIsAvailableBeforeFolderMeasurementAndCleanupDropsOldBreakdown() {
        let live = DiskSpaceSnapshot(volumeID: "fixture", capacityBytes: 1000, availableBytes: 100,
                                     measuredAt: Date(timeIntervalSince1970: 200))
        var old = SpaceOverview(capacity: 1000, free: 50, purgeable: 0, entries: [], duration: 1)
        old.measuredAt = Date(timeIntervalSince1970: 100)
        let model = SpaceOverviewModel(cached: (old, old.measuredAt!), diskSpace: live)
        XCTAssertEqual(model.diskSpace?.availableBytes, 100)
        XCTAssertFalse(model.measuring, "capacity does not require walking folders")
        XCTAssertNotNil(model.overview)
        model.invalidateAfterCleanup()
        XCTAssertNil(model.overview)
        XCTAssertNil(model.measuredAt)
        XCTAssertTrue(model.partial.isEmpty)
        XCTAssertFalse(model.stopped, "next open may refresh instead of showing old results as stopped")
        XCTAssertNotNil(model.diskSpace)
    }

    @MainActor
    func testIncompleteUpdatesUseAttemptsToRejectOlderResultsWithTheSameMeasuredCount() {
        let model = SpaceOverviewModel(cached: nil, diskSpace: nil)
        let old = SpaceOverview.Entry(id: "apps", title: "Apps", bytes: 10, children: [], complete: false,
                                       measuredLocations: 0, totalLocations: 2, attemptedLocations: 1, sizeState: .incomplete)
        var latest = old; latest.bytes = 20; latest.attemptedLocations = 2
        model.acceptEntry(old)
        model.acceptEntry(latest)
        model.acceptEntry(old)
        XCTAssertEqual(model.partial.first?.bytes, 20)
        XCTAssertEqual(model.partial.first?.attemptedLocations, 2)
    }

    @MainActor func testGrowthRowShowsFolderNameOverParent() {
        let home = "/Users/someone"
        let folder = SpaceGrowth.Item(title: home + "/.cache", path: home + "/.cache", changeBytes: 3_000_000_000, currentBytes: 40_000_000_000)
        XCTAssertEqual(DiskOverviewView.growthLabel(folder, home: home).title, ".cache")
        XCTAssertEqual(DiskOverviewView.growthLabel(folder, home: home).caption, tr("Home folder"))
        let named = SpaceGrowth.Item(title: "Xcode", path: home + "/Library/Developer/Xcode", changeBytes: 1, currentBytes: 1)
        XCTAssertEqual(DiskOverviewView.growthLabel(named, home: home).title, "Xcode")
        XCTAssertEqual(DiskOverviewView.growthLabel(named, home: home).caption, "~/Library/Developer/Xcode")
        let heading = SpaceGrowth.Item(title: "Caches", path: nil, changeBytes: 1, currentBytes: 1)
        XCTAssertNil(DiskOverviewView.growthLabel(heading).caption)
    }

    @MainActor func testFooterSaysWhenTheSelectionSpansOtherCategories() {
        XCTAssertEqual(DiskCategoryPage.selectionText(total: 3, here: 3), trCount(3, "%1$@ item selected", "%1$@ items selected"))
        let mixed = DiskCategoryPage.selectionText(total: 5, here: 0)
        XCTAssertEqual(mixed, tr("%1$@ selected in all · %2$@ on this page", "5", "0"))
        XCTAssertNotEqual(mixed, trCount(5, "%1$@ item selected", "%1$@ items selected"))
    }

    /// Each read waits for `release`, then reports whether it was cancelled.
    @MainActor private func held(_ calls: Calls, _ release: DispatchSemaphore) -> SpaceOverviewModel {
        SpaceOverviewModel(cached: nil, diskSpace: nil, read: { token, _ in
            _ = calls.next(); _ = release.wait(timeout: .now() + 5)
            var overview = SpaceOverview(capacity: 100, free: 10, purgeable: 0, entries: [], duration: 1)
            overview.cancelled = token.isCancelled
            overview.measuredAt = Date(); overview.language = L10n.current.rawValue; overview.sizeVersion = 1
            return overview
        }, save: { _ in }, readDiskSpace: { nil })
    }
    @MainActor private func until(_ done: () -> Bool) async throws {
        for _ in 0..<300 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done())
    }

    @MainActor func testLeavingResumesOnReturnButPressingStopDoesNot() async throws {
        let calls = Calls(), release = DispatchSemaphore(value: 0), model = held(calls, release), page = UUID()
        model.setVisible(true, owner: page)
        try await until { calls.value == 1 }
        model.setVisible(false, owner: page); release.signal()
        try await until { !model.measuring }
        XCTAssertFalse(model.stopped, "leaving is not pressing Stop")
        XCTAssertEqual(calls.value, 1, "nothing restarts while nobody looks")
        model.setVisible(true, owner: page)
        try await until { calls.value == 2 }
        model.stop(); model.setVisible(false, owner: page); release.signal()
        try await until { !model.measuring }
        XCTAssertTrue(model.stopped)
        model.setVisible(true, owner: page)
        XCTAssertFalse(model.measuring, "a measurement the user stopped stays stopped")
        XCTAssertEqual(calls.value, 2)
    }

    @MainActor func testReturningBeforeThePausedReaderEndsMeasuresAgain() async throws {
        let calls = Calls(), release = DispatchSemaphore(value: 0), model = held(calls, release), page = UUID()
        model.setVisible(true, owner: page)
        try await until { calls.value == 1 }
        model.setVisible(false, owner: page); model.setVisible(true, owner: page)
        release.signal()
        try await until { calls.value == 2 }
        release.signal()
        try await until { !model.measuring }
        XCTAssertNotNil(model.overview); XCTAssertFalse(model.stopped)
    }

    @MainActor func testClosingTheWindowResumesAndAnOverlappingPageKeepsMeasuring() async throws {
        let calls = Calls(), release = DispatchSemaphore(value: 0), model = held(calls, release), old = UUID(), new = UUID()
        model.setVisible(true, owner: old)
        try await until { calls.value == 1 }
        model.setVisible(true, owner: new); model.setVisible(false, owner: old)
        XCTAssertFalse(model.stopping, "the replaced page must not stop its replacement")
        model.retireVisibility(); release.signal()
        try await until { !model.measuring }
        XCTAssertFalse(model.stopped)
        model.setVisible(true, owner: UUID())
        try await until { calls.value == 2 }
        release.signal()
        try await until { !model.measuring }
        XCTAssertNotNil(model.overview)
    }
}
