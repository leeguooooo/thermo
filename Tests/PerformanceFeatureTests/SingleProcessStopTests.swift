import Combine
import Foundation
import XCTest
@testable import CleanKit
@testable import PerformanceFeature

/// Ending one hand-picked process from the Memory page, against real disposable processes.
final class SingleProcessStopTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("com.example.thermo-stop-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    /// A private copy, so the executable is neither a system path nor shared with anything else.
    private func binary(_ source: String, named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: url)
        let signer = Process(); signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = ["--force", "--sign", "-", url.path]
        signer.standardError = FileHandle.nullDevice
        try signer.run(); signer.waitUntilExit()
        XCTAssertEqual(signer.terminationStatus, 0)
        return url
    }
    private func start(_ url: URL, _ arguments: [String]) throws -> (Process, ProcessIdentity) {
        let process = Process(); process.executableURL = url; process.arguments = arguments
        try process.run()
        addTeardownBlock { if process.isRunning { kill(process.processIdentifier, SIGKILL) }; process.waitUntilExit() }
        return (process, try XCTUnwrap(ProcessTable.identity(process.processIdentifier)))
    }

    func testOrdinaryProcessStopsAfterBeingAsked() throws {
        let (process, identity) = try start(try binary("/bin/sleep", named: "worker"), ["60"])
        let result = SystemPulse.perform(.init(identity: identity, name: "worker"), grace: 5)
        XCTAssertEqual(result, .stopped)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGTERM)
    }

    func testAgentSessionNeedsTheExplicitManualCapability() throws {
        let (process, identity) = try start(try binary("/bin/sleep", named: "claude"), ["60"])
        XCTAssertEqual(SystemPulse.perform(.init(identity: identity, name: "claude"), grace: 1), .protected)
        XCTAssertTrue(process.isRunning, "the default path must not signal an agent session")
        XCTAssertEqual(SystemPulse.perform(.init(identity: identity, name: "claude", agentSession: true), grace: 5), .stopped)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, SIGTERM)
    }

    func testProcessIgnoringTheRequestIsReportedThenForced() throws {
        let shell = try binary("/bin/dash", named: "stubborn")
        let ready = FileManager.default.temporaryDirectory.appendingPathComponent("stubborn-ready-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: ready) }
        let (process, identity) = try start(shell, ["-c", "trap '' TERM; : > \"$0\"; while :; do /bin/sleep 1; done", ready.path])
        // Under a loaded machine the shell may not have installed the trap after a fixed delay; wait for it to say so.
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: ready.path) && Date() < deadline { usleep(20_000) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "the shell never installed its TERM trap")
        XCTAssertEqual(SystemPulse.perform(.init(identity: identity, name: "stubborn"), grace: 1), .stillRunning)
        XCTAssertTrue(process.isRunning)
        XCTAssertEqual(SystemPulse.perform(.init(identity: identity, name: "stubborn", force: true), grace: 5), .killed)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, SIGKILL)
    }

    private final class Reviews: @unchecked Sendable {
        private let lock = NSLock(); private var seen: [(MachinePulse.Hog, MachinePulse)] = [], recorded: [PulseActionReview] = []
        func see(_ hog: MachinePulse.Hog, _ before: MachinePulse) { lock.lock(); seen.append((hog, before)); lock.unlock() }
        func record(_ r: PulseActionReview) { lock.lock(); recorded.append(r); lock.unlock() }
        var all: ([(MachinePulse.Hog, MachinePulse)], [PulseActionReview]) { lock.lock(); defer { lock.unlock() }; return (seen, recorded) }
    }

    /// The Memory page lists every program and holds no live pulse, so nothing has been sampled here.
    @MainActor func testQuittingAProgramOutsideTheLiveListIsStillReviewedAndJournaled() async throws {
        let (process, identity) = try start(try binary("/bin/sleep", named: "worker"), ["60"])
        var hog = MachinePulse.Hog(id: "cmd:worker", name: "worker", cpu: 0, memoryKB: 2048, pids: [identity.pid], app: nil, quittable: true)
        hog.processIdentities = [identity]
        let reviews = Reviews(), journaled = expectation(description: "journal written")
        let pulse = SystemPulse(reviewDelay: 0.1, quitGrace: 0.2, closedAppsDefaults: nil, readActionReview: { target, before, action in
            reviews.see(target, before)
            var after = before; after.sampled = before.sampled.addingTimeInterval(5)
            return PulseActionReview(action: action, target: target, before: before, after: after, afterTarget: nil)
        }, recordActionReview: { reviews.record($0); journaled.fulfill() })
        XCTAssertNil(pulse.current)
        let asked = Date()
        pulse.quit(hog)
        XCTAssertTrue(pulse.actionReviewInFlight)
        await fulfillment(of: [journaled], timeout: 10)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, SIGTERM)
        let (seen, recorded) = reviews.all
        XCTAssertEqual(seen.map(\.0.id), ["cmd:worker"])
        XCTAssertEqual(seen.first.map { $0.1.sampled >= asked && $0.1.load1.isFinite && $0.1.cores > 0 }, true, "the reading was taken for this action")
        XCTAssertEqual(recorded.map(\.program), ["worker"])
        XCTAssertEqual(recorded.map(\.outcome), [.stopped])
        await pulse.finishStoppingFeature()
    }

    func testReviewBaselinePrefersAFreshLiveRowAndNeverAnOldReading() {
        let now = Date()
        func hog(_ id: String, _ kb: Int) -> MachinePulse.Hog { .init(id: id, name: id, cpu: 0, memoryKB: kb, pids: [1], app: nil, quittable: true) }
        func pulse(_ age: TimeInterval) -> MachinePulse {
            .init(load1: age, load5: 0, cores: 8, thermal: .nominal, memory: .normal, swapUsedMB: 0, hogs: [hog("listed", 900)], sampled: now.addingTimeInterval(-age))
        }
        func baseline(_ id: String, _ current: MachinePulse?) -> (Int, Double) {
            let found = SystemPulse.reviewBaseline(hog(id, 100), current: current, now: now) { _ in pulse(0) }
            return (found.target.memoryKB, found.before.load1)
        }
        XCTAssertTrue(baseline("listed", pulse(3)) == (900, 3))
        XCTAssertTrue(baseline("other", pulse(3)) == (100, 3))
        XCTAssertTrue(baseline("listed", pulse(3600)) == (100, 0))
        XCTAssertTrue(baseline("listed", nil) == (100, 0))
    }

    final class Calls: @unchecked Sendable {
        private let lock = NSLock(); private var performed = 0, recorded: [SystemPulse.SingleStopResult] = []
        func perform() { lock.lock(); performed += 1; lock.unlock() }
        func record(_ r: SystemPulse.SingleStopResult) { lock.lock(); recorded.append(r); lock.unlock() }
        var counts: (Int, [SystemPulse.SingleStopResult]) { lock.lock(); defer { lock.unlock() }; return (performed, recorded) }
    }
    private func fixture(force: Bool = false) -> SystemPulse.SingleStop {
        .init(identity: .init(pid: 4242, uid: getuid(), started: Date(timeIntervalSince1970: 100), executable: "/fixture/worker"),
              name: "worker", force: force, memoryKB: 2048)
    }
    /// Runs `end` with a stand-in for the signal and waits until the row is no longer marked busy.
    @MainActor private func run(_ pulse: SystemPulse, _ stop: SystemPulse.SingleStop, result: SystemPulse.SingleStopResult, calls: Calls) async {
        let finished = expectation(description: "end finished")
        var seenBusy = false
        let observation = pulse.$ending.sink { ending in
            if ending.contains(stop.identity.pid) { seenBusy = true } else if seenBusy { finished.fulfill(); seenBusy = false }
        }
        pulse.end(stop, grace: 0, perform: { _, _ in calls.perform(); return result }, record: { _, r in calls.record(r) })
        XCTAssertTrue(pulse.ending.contains(stop.identity.pid), "the row shows progress as soon as the action starts")
        await fulfillment(of: [finished], timeout: 10)
        observation.cancel()
    }

    @MainActor func testSwitchedOffFeatureSendsNothing() {
        let calls = Calls()
        let pulse = SystemPulse(actionsAllowed: { false })
        pulse.end(fixture(), perform: { _, _ in calls.perform(); return .stopped }, record: { _, r in calls.record(r) })
        XCTAssertTrue(pulse.ending.isEmpty)
        XCTAssertEqual(calls.counts.0, 0)
        XCTAssertNotNil(pulse.quitProblem, "a confirmed action that does nothing has to say why")
    }

    @MainActor func testStoppedProcessReportsWhatWasFreedAndIsRecorded() async {
        let calls = Calls(), pulse = SystemPulse()
        await run(pulse, fixture(), result: .stopped, calls: calls)
        XCTAssertEqual(calls.counts.0, 1); XCTAssertEqual(calls.counts.1, [.stopped])
        XCTAssertNil(pulse.unresponsive); XCTAssertNil(pulse.quitProblem)
        XCTAssertEqual(pulse.actionFeedback?.contains("4242"), true)
    }

    @MainActor func testUnresponsiveProcessOffersForceAndAFailedForceIsAProblem() async {
        let calls = Calls(), pulse = SystemPulse()
        await run(pulse, fixture(), result: .stillRunning, calls: calls)
        XCTAssertEqual(pulse.unresponsive, fixture())
        XCTAssertNil(pulse.actionFeedback)
        await run(pulse, fixture(force: true), result: .stillRunning, calls: calls)
        XCTAssertNil(pulse.unresponsive, "a new attempt clears the earlier offer")
        XCTAssertEqual(pulse.quitProblem?.contains("4242"), true)
        await run(pulse, fixture(), result: .protected, calls: calls)
        XCTAssertNotNil(pulse.quitProblem); XCTAssertNil(pulse.actionFeedback)
    }

    @MainActor func testForceQuitAppIsOfferedForReopeningAndTheOfferSurvivesARelaunch() async throws {
        let suite = "com.example.pulse-closed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let path = "/System/Applications/Calculator.app"
        var stop = fixture(force: true); stop.application = true; stop.appPath = path; stop.name = "Calculator"
        let calls = Calls(), pulse = SystemPulse(closedAppsDefaults: defaults)
        await run(pulse, stop, result: .killed, calls: calls)
        XCTAssertEqual(pulse.closedApps.map(\.path), [path])
        XCTAssertEqual(pulse.closedAppsToOffer(running: [path]), [], "an app the user reopened by hand needs no offer")
        XCTAssertEqual(pulse.closedAppsToOffer(running: []).map(\.name), ["Calculator"])

        let relaunched = SystemPulse(closedAppsDefaults: defaults)
        XCTAssertEqual(relaunched.closedApps.map(\.path), [path])
        let old = [SystemPulse.ClosedApp(name: "Old", path: path, closed: Date().addingTimeInterval(-90_000)),
                   SystemPulse.ClosedApp(name: "Gone", path: "/Applications/com.example.missing.app")]
        defaults.set(try JSONEncoder().encode(old), forKey: "pulse.closedApps")
        XCTAssertEqual(SystemPulse.loadClosedApps(defaults), [], "day-old and uninstalled apps are not offered")

        let failed = expectation(description: "failed"), opened = expectation(description: "opened")
        let app = try XCTUnwrap(relaunched.closedApps.first)
        relaunched.reopen(app) { _, done in done(false); failed.fulfill() }
        await fulfillment(of: [failed], timeout: 5)
        await Task.yield(); try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNotNil(relaunched.restartProblem); XCTAssertEqual(relaunched.closedApps.count, 1)
        relaunched.reopen(app) { url, done in XCTAssertEqual(url.path, path); done(true); opened.fulfill() }
        await fulfillment(of: [opened], timeout: 5)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(relaunched.closedApps.isEmpty); XCTAssertNil(relaunched.restartProblem)
    }

    @MainActor func testEndedCommandLineProcessIsNotOfferedForReopening() async {
        let calls = Calls(), pulse = SystemPulse(closedAppsDefaults: nil)
        await run(pulse, fixture(force: true), result: .killed, calls: calls)
        XCTAssertTrue(pulse.closedApps.isEmpty)
    }

    func testAnAppThatDoesNotQuitGetsTheForceQuitWording() {
        var app = fixture(); app.application = true; app.appPath = "/Applications/Example.app"
        XCTAssertFalse(SystemPulse.unresponsiveText(app).contains("4242"), "an app is named, not given as a PID")
        XCTAssertNotEqual(SystemPulse.unresponsiveText(app), SystemPulse.unresponsiveText(fixture()))
        XCTAssertTrue(SystemPulse.unresponsiveText(fixture()).contains("4242"))
    }

    func testEndingAWholeProgramSkipsAgentsAndChangedIdentities() throws {
        let worker = try binary("/bin/sleep", named: "worker")
        let (first, a) = try start(worker, ["60"]), (second, b) = try start(worker, ["60"])
        let (agent, c) = try start(try binary("/bin/sleep", named: "claude"), ["60"])
        var stale = b; stale.started = b.started.addingTimeInterval(-60)
        // Even if an agent identity were handed in, this path has no capability to end it.
        let stop = SystemPulse.ProgramStop(id: "program:cmd:worker", name: "worker",
                                           rows: [.init(project: "~/a", identities: [a]), .init(project: "~/b", identities: [stale, c])])
        let result = SystemPulse.perform(stop, grace: 5)
        XCTAssertEqual(result, .init(ended: 1, stillRunning: 0, skipped: 2))
        first.waitUntilExit()
        XCTAssertEqual(first.terminationStatus, SIGTERM)
        XCTAssertTrue(second.isRunning); XCTAssertTrue(agent.isRunning)
    }

    func testEndingLeftBehindProcessesNamesOnlyThose() {
        func identity(_ pid: pid_t) -> ProcessIdentity { .init(pid: pid, uid: getuid(), started: Date(timeIntervalSince1970: 1_000), executable: "/opt/tools/workerd") }
        func row(_ project: String, _ pids: [(pid_t, Bool)], quittable: Bool = true) -> MachinePulse.Hog {
            var h = MachinePulse.Hog(id: "cmd:workerd|" + project, name: "workerd", cpu: 0, memoryKB: pids.count * 100, pids: pids.map(\.0),
                                     app: nil, quittable: quittable, project: project)
            h.parts = pids.map { .init(pid: $0.0, role: "main", memoryKB: 100, residentKB: nil, cpu: 0, uptime: nil,
                                       starterExited: $0.1 ? true : nil, stop: quittable ? .end : nil) }
            h.processIdentities = pids.map { identity($0.0) }
            return h
        }
        let program = MemoryProgram(id: "program:cmd:workerd", name: "workerd",
                                    contexts: [row("~/tests", [(1, true), (2, true)]), row("~/server", [(3, false)]),
                                               row("~/mixed", [(4, true), (5, false)]), row("~/protected", [(6, true)], quittable: false)])
        let stop = SystemPulse.ProgramStop.starterExited(in: program)
        XCTAssertEqual(stop?.identities.map(\.pid), [1, 2, 4])
        XCTAssertEqual(stop?.rows.map(\.project), ["~/tests", "~/mixed"])
        XCTAssertEqual(stop?.leftAlone, 3)
        XCTAssertEqual(stop?.memoryKB, 300)
        XCTAssertEqual(stop?.starterExitedOnly, true)
        XCTAssertNil(SystemPulse.ProgramStop.starterExited(in: MemoryProgram(id: "p", name: "workerd", contexts: [row("~/server", [(3, false)])])))
    }

    func testReusedOrExitedPIDSendsNothing() throws {
        let (process, identity) = try start(try binary("/bin/sleep", named: "worker"), ["60"])
        var stale = identity; stale.started = identity.started.addingTimeInterval(-60)
        var signals = 0
        let result = SystemPulse.perform(.init(identity: stale, name: "worker", force: true), grace: 1) { _, _ in signals += 1; return true }
        XCTAssertEqual(result, .changed)
        XCTAssertEqual(signals, 0)
        XCTAssertTrue(process.isRunning)
    }
}
