import XCTest
@testable import AgentDoctor
@testable import AgentDiagnosticsFeature

final class AgentPresentationTests:XCTestCase {
    @MainActor func testSearchThatHidesProblemsDoesNotSayNothingToFix() {
        let broken = AgentItem(id: "a", area: .hooks, agent: "claude", name: "Broken", detail: "", enabled: true, severity: .error)
        let fine = AgentItem(id: "b", area: .hooks, agent: "claude", name: "Fine", detail: "", enabled: true)
        let report = DoctorReport(generated: Date(), inventory: Inventory(), findings: [], items: [broken, fine], processes: [], sessions: 0)
        let found = AreaPage.matches(in: report, area: .hooks, query: "Fine")
        XCTAssertEqual(found.items.map(\.id), ["b"])
        XCTAssertFalse(AreaPage.showsVerdict(items: found.items, notes: found.notes, query: "Fine"))
        XCTAssertTrue(AreaPage.showsVerdict(items: [], notes: [], query: "zzz"), "an empty search still says so")
        XCTAssertTrue(AreaPage.showsVerdict(items: [fine], notes: [], query: ""))
    }
    @MainActor func testDiagnosticsCannotScanDuringBatchFix() {
        let scanner = AgentScanner()
        scanner.batch = AgentScanner.Batch(total: 2)
        XCTAssertTrue(scanner.busy)
        scanner.scan()
        XCTAssertFalse(scanner.scanning)
        scanner.batch?.finished = true
        XCTAssertFalse(scanner.busy)
    }
}
