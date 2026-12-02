import AgentCore
import XCTest
@testable import HistoryFeature

final class HistoryImpactTests: XCTestCase {
    @MainActor func testLookupReachesPastTheFirstTwoHundredItemsAndPreservesMissReason() {
        var rows = (0..<230).map { OperationRecord.Item(target: "/qa/file-\($0)", status: "done") }
        rows.append(.init(target: "/qa/report-final", status: "failed", detail: "Destination occupied"))
        rows.append(.init(target: "/qa/skipped", status: "skipped", detail: "Not owned"))
        let record = OperationRecord(feature: "clean", action: "trash", subject: "Cleanup", outcome: "partial", items: rows,
                                     undo: .init(kind: "trashBatch", ref: "owned"))
        let term = HistoryImpact.itemSearch("  occupied  ", in: record)
        XCTAssertEqual(term, "occupied")
        XCTAssertEqual(rows.filter { HistoryImpact.matches($0, search: term) }.map(\.target), ["/qa/report-final"])
        XCTAssertEqual(rows.filter(HistoryImpact.needsAttention).map(\.target), ["/qa/report-final", "/qa/skipped"])
        XCTAssertTrue(HistoryImpact.itemSearch("Cleanup", in: record).isEmpty)
        XCTAssertTrue(HistoryOutcome.partial.includes(record) && HistoryRecovery.trashBatch.includes(record))
        XCTAssertFalse(HistoryOutcome.failed.includes(record))
    }

    func testRecoveryFilterRequiresAnActualTrashBatchReviewRoute() {
        let rows = [OperationRecord.Item(target: "item", status: "done")]
        let other = OperationRecord(feature: "claudeReset", action: "reset", items: rows, undo: .init(kind: "claudeReset", ref: "owned"))
        let permanent = OperationRecord(feature: "clean", action: "delete", items: rows)
        for record in [other, permanent] {
            XCTAssertTrue(HistoryOutcome.succeeded.includes(record))
            XCTAssertFalse(HistoryRecovery.trashBatch.includes(record))
        }
        XCTAssertTrue(HistoryRecovery.recorded.includes(other))
        XCTAssertFalse(HistoryRecovery.recorded.includes(permanent))
        XCTAssertFalse(HistoryRecovery.unrecorded.includes(other))
        XCTAssertTrue(HistoryRecovery.unrecorded.includes(permanent))
    }
}
