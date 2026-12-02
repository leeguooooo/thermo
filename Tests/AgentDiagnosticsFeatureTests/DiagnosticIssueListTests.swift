import XCTest
@testable import AgentDoctor
@testable import AgentDiagnosticsFeature

final class DiagnosticIssueListTests: XCTestCase {
    func testIssueQueueCountsAffectedItemsOnceAndOpensTheHighestSeverityCause() {
        let hook = AgentItem(id: "a", area: .hooks, agent: "fixture", name: "Shared", detail: "first source", enabled: true)
        let plugin = AgentItem(id: "b", area: .plugins, agent: "fixture", name: "Shared", detail: "second source", enabled: true, severity: .warning)
        var warning = Finding(.warning, .hooks, agent: "fixture", subject: "Shared", "Slow")
        warning.item = hook.id
        var error = Finding(.error, .hooks, agent: "fixture", subject: "Shared", "Missing", fix: "Choose an available executable")
        error.item = hook.id
        var orphan = Finding(.warning, .skills, agent: "fixture", subject: "Unassigned", "Unknown location")
        orphan.item = "not-in-inventory"
        let info = Finding(.info, .skills, agent: "fixture", subject: "Note", "Informational only")
        let report = DoctorReport(generated: Date(), inventory: .init(), findings: [warning, orphan, info, error], items: [plugin, hook], processes: [], sessions: 0)
        let issues = DiagnosticIssue.issues(in: report)
        XCTAssertEqual(issues.count, report.problemCount)
        XCTAssertEqual(Set(issues.map(\.id)).count, 3)
        XCTAssertEqual(issues.first?.id, .item(hook.id))
        XCTAssertEqual(issues.first?.severity, .error)
        XCTAssertEqual(issues.first?.message, error.message)
        XCTAssertEqual(issues.first?.item?.detail, "first source")
        XCTAssertEqual(issues.filter { $0.matches(severity: .warning, area: .skills) }.first?.finding, orphan)
        XCTAssertTrue(issues.filter { $0.matches(severity: .error, area: .plugins) }.isEmpty)
    }
}
