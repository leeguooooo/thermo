import XCTest
import ThermoL10n
@testable import AgentDoctor
@testable import AgentDiagnosticsFeature
import NativeFeatureAPI

final class AgentCancellationTests: XCTestCase {
    @MainActor func testStopCheckingDoesNotInterruptConfirmedRepairBatch() async throws {
        let entered = expectation(description: "repair entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let report = DoctorReport(generated: Date(), inventory: Inventory(), findings: [], items: [], processes: [], sessions: 0)
        let scanner = AgentScanner()
        let item = AgentItem(id: "fixture", area: .plugins, agent: "fixture", name: "Fixture", detail: "", source: nil, enabled: true, severity: .warning)
        let action = Action(id: "fixture", kind: .fix, title: "Fixture", summary: "", steps: [], destructive: false)
        scanner.performAll([(item, action)], executor: { _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return ActionResult(ok: true, log: ["fixture completed"], backups: [])
        }, rescan: { report })
        await fulfillment(of: [entered], timeout: 2)
        scanner.stopScan()
        XCTAssertTrue(scanner.batching)
        XCTAssertFalse(scanner.stopRequested)
        release.signal()
        try await waitForIdle(scanner)
        XCTAssertEqual(scanner.history.count, 1)
        XCTAssertTrue(scanner.history[0].result.ok)
    }
    @MainActor func testStopWaitsForExitKeepsPreviousReportAndAllowsExplicitRetry() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let previous = DoctorReport(generated: Date(timeIntervalSince1970: 1), inventory: Inventory(), findings: [], items: [], processes: [], sessions: 0)
        let newer = DoctorReport(generated: Date(timeIntervalSince1970: 2), inventory: Inventory(), findings: [], items: [], processes: [], sessions: 0)
        let scanner = AgentScanner(diagnose: {
            _ = release.wait(timeout: .now() + 3)
            return newer
        })
        scanner.report = previous
        scanner.scan()
        scanner.stopScan()
        XCTAssertTrue(scanner.scanning)
        XCTAssertTrue(scanner.stopRequested)
        release.signal()
        try await waitForIdle(scanner)
        XCTAssertTrue(scanner.stopped)
        XCTAssertEqual(scanner.report?.generated, previous.generated)
        scanner.scan(ifOlderThan: 60)
        XCTAssertFalse(scanner.scanning)
        release.signal()
        scanner.scan()
        try await waitForIdle(scanner)
        XCTAssertFalse(scanner.stopped)
        XCTAssertEqual(scanner.report?.generated, newer.generated)
    }

    @MainActor func testClosingTheWindowMidCheckIsNotAStopAndTheNextVisitChecksAgain() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let fresh = DoctorReport(generated: Date(), inventory: Inventory(), findings: [], items: [], processes: [], sessions: 0)
        let scanner = AgentScanner(diagnose: { _ = release.wait(timeout: .now() + 3); return fresh })
        scanner.scan()
        scanner.pauseScan()
        release.signal()
        try await waitForIdle(scanner)
        XCTAssertFalse(scanner.stopped, "nobody pressed Stop")
        XCTAssertNil(scanner.report)
        scanner.scan(ifOlderThan: 60)
        XCTAssertTrue(scanner.scanning)
        release.signal()
        try await waitForIdle(scanner)
        XCTAssertNotNil(scanner.report)
    }

    @MainActor func testReopeningWhileTheClosedCheckWindsDownStartsAFreshOne() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let fresh = DoctorReport(generated: Date(), inventory: Inventory(), findings: [], items: [], processes: [], sessions: 0)
        let scanner = AgentScanner(diagnose: { _ = release.wait(timeout: .now() + 3); return fresh })
        scanner.scan()
        scanner.pauseScan()
        scanner.scan(ifOlderThan: 60)
        release.signal(); release.signal()
        try await waitForIdle(scanner)
        XCTAssertFalse(scanner.stopped)
        XCTAssertNotNil(scanner.report)
    }

    @MainActor func testClosingTheWindowKeepsAStopTheUserAskedFor() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let fresh = DoctorReport(generated: Date(), inventory: Inventory(), findings: [], items: [], processes: [], sessions: 0)
        let scanner = AgentScanner(diagnose: { _ = release.wait(timeout: .now() + 3); return fresh })
        scanner.scan()
        scanner.stopScan()
        scanner.pauseScan()
        release.signal()
        try await waitForIdle(scanner)
        XCTAssertTrue(scanner.stopped)
        scanner.scan(ifOlderThan: 60)
        XCTAssertFalse(scanner.scanning)
    }

    @MainActor func testRepairAfterAStoppedCheckClearsTheStoppedStateAndCountsGeneralProblems() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let old = DoctorReport(generated: Date(timeIntervalSince1970: 1), inventory: Inventory(), findings: [], items: [], processes: [], sessions: 0)
        let unattached = Finding(.warning, .processes, agent: "codex", subject: "state.sqlite", "large log")
        let after = DoctorReport(generated: Date(), inventory: Inventory(), findings: [unattached], items: [], processes: [], sessions: 0)
        let scanner = AgentScanner(diagnose: { _ = release.wait(timeout: .now() + 3); return after })
        scanner.report = old
        scanner.scan()
        scanner.stopScan()
        release.signal()
        try await waitForIdle(scanner)
        XCTAssertTrue(scanner.stopped)
        let item = AgentItem(id: "fixture", area: .plugins, agent: "fixture", name: "Fixture", detail: "", source: nil, enabled: true, severity: .warning)
        let action = Action(id: "fixture", kind: .fix, title: "Fixture", summary: "", steps: [], destructive: false)
        scanner.performAll([(item, action)], executor: { _ in ActionResult(ok: true, log: [], backups: []) }, rescan: { after })
        try await waitForIdle(scanner)
        XCTAssertFalse(scanner.stopped, "the report on screen is complete and new")
        XCTAssertEqual(scanner.report?.generated, after.generated)
        XCTAssertEqual(scanner.batch?.after, 1, "a problem without an item is still a problem left")
    }

    @MainActor private func waitForIdle(_ scanner: AgentScanner) async throws {
        let deadline = Date().addingTimeInterval(3)
        while scanner.busy && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertFalse(scanner.busy)
    }
}
