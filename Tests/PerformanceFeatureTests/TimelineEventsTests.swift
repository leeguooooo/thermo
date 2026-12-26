import XCTest
import AgentCore
import ThermoL10n
@testable import CleanKit
@testable import PerformanceFeature

@MainActor
final class TimelineEventsTests: XCTestCase {
    override func tearDown() { L10n.override = nil }

    func hog(_ name: String, cpu: Double, project: String? = nil, owner: String? = nil) -> MachinePulse.Hog {
        MachinePulse.Hog(id: name + "|" + (project ?? ""), name: name, cpu: cpu, memoryKB: 1, pids: [1], app: nil, quittable: false,
                         project: project, owner: owner)
    }
    func pulse(_ hogs: [MachinePulse.Hog]) -> MachinePulse {
        MachinePulse(load1: 4, load5: 4, cores: 8, thermal: .nominal, memory: .normal, swapUsedMB: 0, hogs: hogs, sampled: Date())
    }

    func testBusyAndCalmUseHysteresisAndNameTheSource() {
        L10n.override = .english
        let events = TimelineEvents()
        let t0 = Date()
        events.observe(pulse([hog("swift-build", cpu: 350, project: "~/github.com/thermo", owner: "Claude Code")]), now: t0)
        XCTAssertEqual(events.events.map(\.text), ["swift-build (thermo · Claude Code) became busy"])
        // Between the thresholds: neither busy again nor calm. Watched all along, so no pause resets the clock.
        for second in stride(from: 10.0, to: 180, by: 10) {
            events.observe(pulse([hog("swift-build", cpu: 50, project: "~/github.com/thermo", owner: "Claude Code")]), now: t0.addingTimeInterval(second))
        }
        XCTAssertEqual(events.events.count, 1)
        events.observe(pulse([]), now: t0.addingTimeInterval(180))
        XCTAssertEqual(events.events.last?.kind, .calm)
        XCTAssertEqual(events.events.last?.text, "swift-build (thermo · Claude Code) calmed down after 3 min")  // the name it had when it got busy
    }

    func testAProgramPushedOffAFullListIsNotCalm() {
        let events = TimelineEvents(), t0 = Date()
        func others(_ cpu: Double) -> [MachinePulse.Hog] { (1...4).map { hog("other\($0)", cpu: cpu) } }
        events.observe(pulse([hog("build", cpu: 90)]), now: t0)
        // Four busier programs, then a big idle one listed for its memory: "build" may still be at 60%.
        events.observe(pulse(others(70) + [hog("big", cpu: 0)]), now: t0.addingTimeInterval(3))
        XCTAssertEqual(events.events.map(\.kind), [.busy])
        // The least busy of the four is below the calm line, so whatever is missing is too.
        events.observe(pulse(others(70).dropLast() + [hog("other4", cpu: 10)]), now: t0.addingTimeInterval(6))
        XCTAssertEqual(events.events.map(\.kind), [.busy, .calm])
    }

    func testAPauseInSamplingForgetsWhatEndedAndRestartsTheClock() {
        L10n.override = .english
        let events = TimelineEvents(), t0 = Date()
        events.observe(pulse([hog("gone", cpu: 90), hog("still", cpu: 90)]), now: t0)
        events.observe(pulse([hog("still", cpu: 90)]), now: t0.addingTimeInterval(600))
        XCTAssertEqual(events.events.map(\.text), ["gone became busy", "still became busy"], "nobody saw when it calmed down")
        events.observe(pulse([]), now: t0.addingTimeInterval(605))
        XCTAssertEqual(events.events.last?.text, "still calmed down after 5 s")
        XCTAssertEqual(events.events.count, 3)
    }

    func testOperationsComeFromTheJournalWithinTheWindowOnly() {
        L10n.override = .english
        let events = TimelineEvents()
        let now = Date()
        let recent = OperationRecord(time: now.addingTimeInterval(-60), feature: "pulse", action: "quit", subject: "Google Chrome",
                                     items: [.init(target: "Google Chrome", status: "done")])
        let old = OperationRecord(time: now.addingTimeInterval(-3600), feature: "clean", action: "trash", items: [.init(target: "/a", status: "done")])
        events.refreshJournal(now: now, read: { [recent, old] })
        XCTAssertEqual(events.events.map(\.text), ["Stopped a program · Google Chrome"])
        // Throttled: a second read within 30 s is skipped.
        events.refreshJournal(now: now.addingTimeInterval(5), read: { [] })
        XCTAssertEqual(events.events.count, 1)
    }
}
