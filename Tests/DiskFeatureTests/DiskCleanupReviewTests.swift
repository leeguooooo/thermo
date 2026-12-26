import ThermoL10n
import CleanKit
import AgentCore
import XCTest
@testable import DiskFeature

final class DiskCleanupReviewTests: XCTestCase {
    @MainActor func model() -> (DiskModel, CleanItem, CleanItem) {
        let a = CleanItem(id: "a", category: .devCaches, title: "Reviewed A", safety: .review, bytes: 100, paths: ["/fixture/a"])
        let b = CleanItem(id: "b", category: .devCaches, title: "Later B", safety: .review, bytes: 200, paths: ["/fixture/b"])
        let model = DiskModel(report: .init(items: [a,b], denied: [], started: Date(timeIntervalSince1970: 100), duration: 0))
        model.selected = [a.id]; return (model,a,b)
    }
    @MainActor func testFilterLimitsSafeAndAISelectionWithoutChangingHiddenOrProtectedItems() throws {
        let cache = CleanItem(id: "cache", category: .system, title: "Xcode", safety: .safe, bytes: 32, paths: ["/fixture/cache"])
        var hidden = cache; hidden.id = "hidden"
        var protected = cache; protected.id = "protected"; protected.blocked = "retained"
        let keep = CleanItem(id: "already-selected", category: .system, title: "Archive", safety: .review, bytes: 9, paths: ["/fixture/archive"])
        let model = DiskModel(report: .init(items: [cache, hidden, protected, keep], denied: [], started: Date(), duration: 0))
        model.selected = [keep.id]
        model.selectVisibleSafe([cache.id, protected.id])
        XCTAssertEqual(model.selected, [cache.id, keep.id])
        XCTAssertEqual(model.aiQuestion(.system, visibleIDs: [cache.id, protected.id]).items.map(\.id), [cache.id])
        XCTAssertTrue(DiskResultFilter.unavailable.matches(protected, model: model))
        XCTAssertFalse(DiskResultFilter.permanent.matches(protected, model: model))
        XCTAssertTrue(DiskResultFilter.permanent.matches(cache, model: model))
        XCTAssertTrue(DiskResultFilter.trash.matches(keep, model: model))
        XCTAssertEqual(Set(try XCTUnwrap(model.cleanupReview()).items.map(\.id)), [cache.id, keep.id])
    }
    @MainActor func testConfirmationContentDoesNotFollowLaterSelection() throws {
        let (model,a,b) = model()
        let review = try XCTUnwrap(model.cleanupReview())
        let confirmation = DiskCleanConfirmation(review: review, confirm: {}, cancel: {})
        let lines = model.planLines
        model.selected = [b.id]
        XCTAssertTrue(lines.contains { $0.contains(a.title) })
        XCTAssertEqual(confirmation.review.lines, lines, "A confirmation must keep the reviewed list rather than follow live selection")
    }
    @MainActor func testChangedSelectionCannotExecuteAnOldReview() throws {
        let (model,_,b) = model(), review = try XCTUnwrap(model.cleanupReview())
        model.selected = [b.id]; model.lastResult = "earlier success"
        XCTAssertFalse(model.isCurrentCleanupReview(review))
        model.clean(review: review)
        XCTAssertNotNil(model.error); XCTAssertNil(model.lastResult); XCTAssertFalse(model.cleaning)
    }
    @MainActor func testSameItemsFromAnotherScanRequireFreshReview() throws {
        let (model,a,b) = model(), review = try XCTUnwrap(model.cleanupReview())
        model.acceptScan(.init(items: [a,b], denied: [], started: Date(timeIntervalSince1970: 200), duration: 0))
        XCTAssertFalse(model.isCurrentCleanupReview(review))
        model.clean(review: review)
        XCTAssertNotNil(model.error); XCTAssertFalse(model.cleaning)
    }
    @MainActor func testChangedCommandOrPartCannotReuseReviewEvenWithSameIDAndScanTime() throws {
        let (model,a,b) = model(), review = try XCTUnwrap(model.cleanupReview())
        var changed = a
        changed.paths = ["/fixture/replaced"]
        changed.commands = [["/usr/bin/true"]]
        model.acceptScan(.init(items: [changed,b], denied: [], started: review.scannedAt!, duration: 0))
        XCTAssertFalse(model.isCurrentCleanupReview(review))
        model.clean(review: review)
        XCTAssertNotNil(model.error); XCTAssertFalse(model.cleaning)
    }
    @MainActor func testUnrelatedProgressDoesNotInvalidateReviewedTargets() throws {
        let (model,_,_) = model(), review = try XCTUnwrap(model.cleanupReview())
        model.error = "other inspection message"; model.lastResult = "earlier result"
        XCTAssertTrue(model.isCurrentCleanupReview(review))
        XCTAssertEqual(review.bytes, 100)
        model.selected = []
        XCTAssertNil(model.cleanupReview())
    }


    @MainActor func testHomeCleanReviewsTickedSafeItemsAndLeavesTheSelectionAlone() throws {
        let safe = CleanItem(id: "safe", category: .system, title: "Logs", safety: .safe, bytes: 10, paths: ["/fixture/safe"])
        let unticked = CleanItem(id: "unticked", category: .system, title: "Kept", safety: .safe, bytes: 20, paths: ["/fixture/unticked"])
        let picked = CleanItem(id: "picked", category: .devCaches, title: "Picked", safety: .review, bytes: 30, paths: ["/fixture/picked"])
        let model = DiskModel()
        model.acceptScan(.init(items: [safe, unticked, picked], denied: [], started: Date(), duration: 0))
        model.toggle(unticked); model.toggle(picked)
        let review = try XCTUnwrap(model.safeCleanupReview())
        XCTAssertEqual(review.items.map(\.id), ["safe"])
        XCTAssertEqual(model.selected, ["safe", "picked"])
        XCTAssertTrue(model.isCurrentCleanupReview(review))
        model.toggle(safe)
        XCTAssertFalse(model.isCurrentCleanupReview(review), "unticking after the review makes it out of date")
        XCTAssertNil(model.safeCleanupReview())
    }
    @MainActor func testOnlyAFinishedCoveringScanIsReusedFromTheMap() {
        var report = ScanReport(items: [], denied: [], started: Date(), duration: 0)
        report.language = L10n.current.rawValue
        report.categories = CleanCategory.allCases
        report.sessionPolicyVersion = ScanOptions.sessionPolicyVersion
        XCTAssertTrue(DiskModel(report: report).hasCurrentResults(category: .projects))
        XCTAssertTrue(DiskModel(report: report).hasCurrentResults(category: nil))
        XCTAssertFalse(DiskModel().hasCurrentResults(category: .projects))
        var stopped = report; stopped.cancelled = true
        var narrow = report; narrow.categories = [.projects]
        var unfinished = report; unfinished.unfinishedCategories = [.projects]
        XCTAssertFalse(DiskModel(report: stopped).hasCurrentResults(category: .projects))
        XCTAssertFalse(DiskModel(report: unfinished).hasCurrentResults(category: .projects))
        XCTAssertTrue(DiskModel(report: narrow).hasCurrentResults(category: .projects))
        XCTAssertFalse(DiskModel(report: narrow).hasCurrentResults(category: .xcode))
        XCTAssertFalse(DiskModel(report: narrow).hasCurrentResults(category: nil))
        let changed = DiskModel(report: report); changed.scope = .ai
        XCTAssertFalse(changed.hasCurrentResults(category: nil))
    }
}

final class CleanDuringScanTests: XCTestCase {
    private func item(_ id: String) -> CleanItem {
        CleanItem(id: id, category: .devCaches, title: id, safety: .safe, bytes: 10, paths: ["/nonexistent/thermo-fixture/" + id])
    }
    @MainActor func testItemCleanedMidScanDoesNotReturnWithTheFinalReport() async throws {
        let a = item("a"), b = item("b"), release = DispatchSemaphore(value: 0), streamed = expectation(description: "streamed")
        let io = DiskScanIO(options: { _, _, _ in ScanOptions() }, cached: { _, _ in nil }, scan: { _, _, _, found in
            found([a]); DispatchQueue.main.async { streamed.fulfill() }
            release.wait()
            return ScanReport(items: [a, b], denied: [], started: Date(), duration: 1)
        })
        let model = DiskModel(scanIO: io, requestNotifications: {})
        // A scratch home: the failed cleanup is logged there, not in the user's operation history.
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-clean-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        model.cleanGuard = Guard(home: home)
        model.scan()
        await fulfillment(of: [streamed], timeout: 5)
        for _ in 0..<100 where model.report?.items.isEmpty != false { try await Task.sleep(nanoseconds: 10_000_000) }
        let review = try XCTUnwrap(model.cleanupReview(of: a))
        XCTAssertTrue(model.scanning)
        model.clean(review: review)
        XCTAssertTrue(model.cleaning, "Cleaning must start while the scan is running")
        for _ in 0..<500 where model.cleaning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.cleaning, "Cleaning must not wait behind the scan")
        release.signal()
        for _ in 0..<500 where model.scanning { try await Task.sleep(nanoseconds: 10_000_000) }
        // The fixture path is missing, so the cleaned item survives only as a blocked remainder,
        // not as the scanner's fresh, cleanable copy.
        XCTAssertEqual(model.report?.items.first { $0.id == "a" }?.cleanable, false)
        XCTAssertEqual(model.report?.items.first { $0.id == "b" }?.cleanable, true)
    }
    @MainActor func testReviewedSelectionStaysValidWhenNewFindingsArrive() throws {
        let a = item("a"), model = DiskModel(report: ScanReport(items: [a], denied: [], started: Date(), duration: 1))
        model.selected = ["a"]
        let single = try XCTUnwrap(model.cleanupReview(of: a))
        model.selected = []
        XCTAssertTrue(model.isCurrentCleanupReview(single), "A row's clean does not depend on what is ticked")
    }
}
