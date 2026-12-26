import AgentCore
import AgentDoctor
import CleanKit
import ModuleKit
import NativeFeatureAPI
import ThermoL10n
import XCTest
@testable import NetworkFeature

/// Stands in for nettop: hands out samples on demand and counts starts and stops.
private final class FakeSource: TrafficSampling, @unchecked Sendable {
    private let lock = NSLock()
    private var receivers: [@Sendable (TrafficEvent) -> Void] = []
    private var stopCount = 0
    var starts: Int { lock.withLock { receivers.count } }
    var stops: Int { lock.withLock { stopCount } }
    func start(_ receive: @escaping @Sendable (TrafficEvent) -> Void) { lock.withLock { receivers.append(receive) } }
    func stop() { lock.withLock { stopCount += 1 } }
    func finish() async {}
    func send(_ bytes: UInt64, at second: UInt64, run: Int? = nil) {
        let receive = lock.withLock { receivers[run ?? receivers.count - 1] }
        receive(.block(.init(rows: [.init(pid: 10, name: "tool", bytesIn: bytes, bytesOut: 0)]), at: second * 1_000_000_000))
    }
    func fail() { lock.withLock { receivers.last }?(.failed) }
}

@MainActor final class NetworkModelTests: XCTestCase {
    private let lookup = TrafficLookup(identity: { .init(pid: $0, uid: 501, started: Date(timeIntervalSince1970: 1), executable: "/opt/tool") }, exists: { _ in true },
                                       owner: { _, name, _ in .init(id: name, name: name, app: nil, label: name, folder: nil) })
    private func settle() async { for _ in 0..<3 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } } }
    private func port(_ pid: Int32 = 800, endable: Bool = true) -> ListeningPort {
        let identity = ProcessIdentity(pid: pid, uid: getuid(), started: Date(timeIntervalSince1970: 1), executable: "/opt/bin/node")
        return .init(transport: .tcp, port: 3000, endpoints: [], process: .init(pid: pid, ppid: 1, name: "node", executable: "/opt/bin/node"),
                     identity: identity, name: "node", folder: nil, endable: endable)
    }
    private func reading() -> PortReading { .init(ports: [port()], sampled: Date(), complete: true) }

    func testNothingRunsUntilThePageIsVisibleOrWhileTheFeatureIsOff() {
        let source = FakeSource()
        let off = NetworkModel(enabled: { false }, source: source, lookup: lookup, readPorts: { XCTFail("off port read"); return nil },
                               endProcess: { _, _ in XCTFail("off end"); fatalError() })
        off.setVisible(true, owner: UUID()); off.setPortsVisible(true, owner: UUID()); off.refreshPorts(); off.end(port())
        XCTAssertEqual(source.starts, 0); XCTAssertFalse(off.samplingActive); XCTAssertTrue(off.ending.isEmpty)
        let on = NetworkModel(source: source, lookup: lookup, readPorts: { XCTFail("hidden port read"); return nil })
        on.refreshPorts()
        XCTAssertEqual(source.starts, 0); XCTAssertFalse(on.samplingActive)
    }

    func testChangingTabsKeepsTheReaderAndClosingEndsIt() async {
        let source = FakeSource(), model = NetworkModel(source: source, lookup: lookup)
        let first = UUID(), second = UUID()
        model.setVisible(true, owner: first)
        source.send(100, at: 2); source.send(300, at: 4); await settle()
        XCTAssertEqual(model.traffic?.bytesIn, 200); XCTAssertEqual(model.traffic?.inRate, 100)
        model.setVisible(false, owner: first); model.pageClosed(); model.setVisible(true, owner: second); await settle()
        XCTAssertEqual(source.starts, 1); XCTAssertEqual(source.stops, 0); XCTAssertEqual(model.traffic?.bytesIn, 200)
        model.setVisible(false, owner: second); model.pageClosed(); await settle()
        XCTAssertEqual(source.stops, 1); XCTAssertNil(model.traffic); XCTAssertFalse(model.samplingActive)
        source.send(900, at: 6); await settle()
        XCTAssertNil(model.traffic, "a late sample must not come back")
        model.setVisible(true, owner: first)
        source.send(5_000, at: 8); await settle()
        XCTAssertEqual(model.traffic?.bytesIn, 0, "a reopened page starts over")
    }

    func testCoveredWindowPausesAndKeepsTheTotal() async {
        let source = FakeSource(), model = NetworkModel(source: source, lookup: lookup), owner = UUID()
        model.setVisible(true, owner: owner); source.send(0, at: 2); source.send(50, at: 4); await settle()
        model.setVisible(false, owner: owner); await settle()
        XCTAssertEqual(source.stops, 1); XCTAssertEqual(model.traffic?.bytesIn, 50)
        model.setVisible(true, owner: owner)
        source.send(70, at: 5, run: 0)
        source.send(9_000, at: 60); source.send(9_010, at: 62); await settle()
        XCTAssertEqual(model.traffic?.bytesIn, 60)
    }

    func testFailureIsShownAndCanBeRetried() async {
        let source = FakeSource(), model = NetworkModel(source: source, lookup: lookup)
        model.setVisible(true, owner: UUID()); source.fail(); await settle()
        XCTAssertTrue(model.trafficFailed); XCTAssertNil(model.traffic); XCTAssertFalse(model.samplingActive)
        model.retryTraffic()
        XCTAssertEqual(source.starts, 2); XCTAssertFalse(model.trafficFailed)
    }

    func testPortsAreReadOnlyWhileTheirTabIsVisible() async {
        let reading = reading()
        let model = NetworkModel(source: FakeSource(), lookup: lookup, portInterval: 3_600, readPorts: { reading }), owner = UUID()
        model.setPortsVisible(true, owner: owner); await model.work.finish()
        XCTAssertEqual(model.ports, reading); XCTAssertTrue(model.samplingActive)
        model.setPortsVisible(false, owner: owner)
        XCTAssertFalse(model.samplingActive)
        model.refreshPorts(); XCTAssertEqual(model.work.count, 0)
    }

    func testEndingSendsTheConfirmedIdentityOnceAndSaysWhatHappened() async {
        let language = L10n.override; L10n.override = .english; defer { L10n.override = language }
        let calls = Calls()
        func result(_ outcome: SlowdownFix.Outcome) -> SlowdownFix.Result {
            .init(pid: 800, name: "node", outcome: outcome, freedKB: 0, swapBefore: nil, swapAfter: nil, loadBefore: 0, loadAfter: nil)
        }
        let stopped = result(.stopped), changed = result(.changed)
        let model = NetworkModel(source: FakeSource(), lookup: lookup, endProcess: { _, identity in
            calls.add(identity) == 1 ? stopped : changed
        })
        model.end(port(endable: false)); XCTAssertTrue(model.ending.isEmpty)
        model.end(port()); model.end(port()); XCTAssertEqual(model.ending, [800])
        await model.work.finish()
        XCTAssertEqual(calls.identities, [port().identity]); XCTAssertTrue(model.ending.isEmpty)
        XCTAssertEqual(model.notice, "node (PID 800) has stopped.")
        model.end(port()); await model.work.finish()
        XCTAssertEqual(model.notice, changed.summary, "a reused PID is reported, not signalled")
    }
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var identities: [ProcessIdentity] = []
        func add(_ value: ProcessIdentity) -> Int { lock.withLock { identities.append(value); return identities.count } }
    }

    func testSessionStaysColdRefusesToStopMidwayAndDrains() async throws {
        let manifest = BuiltinModuleManifests.network, release = DispatchSemaphore(value: 0), entered = expectation(description: "ending")
        var models: [NetworkModel] = []
        let source = FakeSource(), lookup = lookup
        let definition = NativeFeatureDefinition(manifest: manifest, makeSession: { availability in
            NetworkSession(availability: availability, makeModel: { gate in
                let model = NetworkModel(enabled: gate, source: source, lookup: lookup, endProcess: { process, _ in
                    entered.fulfill(); _ = release.wait(timeout: .now() + 5)
                    return .init(pid: process.pid, name: "node", outcome: .stopped, freedKB: 0, swapBefore: nil, swapAfter: nil, loadBefore: 0, loadAfter: nil)
                })
                models.append(model); return model
            })
        })
        let store = NativeFeatureStore(definitions: [definition], enabled: { _ in true })
        store.retireVisibility(); XCTAssertNil(store.quitBlocker()); XCTAssertFalse(store.status(manifest.id).modelLoaded)
        XCTAssertNil(store.page(.init(manifest.id, "not-declared"))); XCTAssertTrue(models.isEmpty)
        XCTAssertNotNil(store.page(.init(manifest.id, "home"))); XCTAssertNotNil(store.page(.init(manifest.id, "ports")))
        XCTAssertEqual(models.count, 1, "both tabs share one model")
        let model = try XCTUnwrap(models.first)
        model.setVisible(true, owner: UUID())
        model.end(port()); await fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(store.quitBlocker()?.route, .init(manifest.id, "ports")); XCTAssertThrowsError(try store.prepareStop(manifest.id))
        release.signal(); await model.work.finish()
        if let drain = try store.prepareStop(manifest.id) { await drain.finish() }
        XCTAssertEqual(source.stops, 1); XCTAssertFalse(store.status(manifest.id).modelLoaded)
        model.setVisible(true, owner: UUID()); XCTAssertEqual(source.starts, 1, "a retired model accepts no work")
    }

    func testRoutesAndTranslations() throws {
        let definition = NetworkFeature.registration()
        XCTAssertEqual(definition.manifest.entries.compactMap(\.scene), ["network", "network:ports"])
        XCTAssertEqual(Set(NetworkTab.allCases.map(\.rawValue)), Set(definition.manifest.entries.map(\.id)))
        let language = L10n.override; L10n.override = .simplifiedChinese; defer { L10n.override = language }
        for text in [definition.manifest.name, definition.manifest.summary] + definition.manifest.entries.map(\.title) + NetworkTab.allCases.map(\.title) {
            XCTAssertNotNil(tr(text).range(of: "\\p{Han}", options: .regularExpression), text)
        }
    }
}

/// The real process handling, driven by harmless scripts instead of nettop.
final class NettopSourceTests: XCTestCase {
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var blocks: [TrafficBlock] = [], failures = 0
        func add(_ event: TrafficEvent) { lock.withLock { if case let .block(block, _) = event { blocks.append(block) } else { failures += 1 } } }
        var state: ([TrafficBlock], Int) { lock.withLock { (blocks, failures) } }
    }
    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<250 where !condition() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), what)
    }

    func testSampleArrivesWithoutTheNextHeaderAndStopEndsTheChild() async {
        let events = Events()
        let source = NettopSource(script: "printf ',bytes_in,bytes_out,\\ntool.7,1,2,\\n'; read -r _")
        source.start { events.add($0) }
        await waitUntil("a sample") { events.state.0.count == 1 }
        XCTAssertEqual(events.state.0.first?.rows, [.init(pid: 7, name: "tool", bytesIn: 1, bytesOut: 2)])
        source.stop(); await source.finish()
        XCTAssertEqual(events.state.1, 0, "a requested stop is not a failure")
    }

    func testChildThatExitsPrintsNonsenseOrStaysSilentIsAFailure() async {
        for script in ["exit 3", "printf ',bytes_in,bytes_out,\\nnonsense\\n'; read -r _", "read -r _"] {
            let events = Events(), source = NettopSource(script: script, firstAnswer: 0.5)
            source.start { events.add($0) }
            await waitUntil(script) { events.state.1 == 1 }
            await source.finish()
            XCTAssertEqual(events.state.0, [])
        }
    }

    /// The shell is the only thing between a crashed Thermo and a spinning nettop.
    func testScriptEndsItsReaderWhenTheLifelineCloses() async throws {
        XCTAssertTrue(NettopSource.script.contains("-t external"))
        let events = Events(), file = FileManager.default.temporaryDirectory.appendingPathComponent("thermo-network-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let script = NettopSource.script.replacingOccurrences(of: "/usr/bin/nettop -P -L 0 -s 2 -x -n -t external -J bytes_in,bytes_out", with: "/bin/sleep 60")
            .replacingOccurrences(of: "child=$!", with: "child=$!; echo $child > '\(file.path)'")
        XCTAssertTrue(script.contains("/bin/sleep 60"))
        let source = NettopSource(script: script)
        source.start { events.add($0) }
        var child: Int32?
        await waitUntil("child started") {
            child = (try? String(contentsOf: file, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return child != nil
        }
        let pid = try XCTUnwrap(child)
        XCTAssertEqual(kill(pid, 0), 0)
        source.stop(); await source.finish()
        XCTAssertEqual(kill(pid, 0), -1); XCTAssertEqual(errno, ESRCH)
    }
}
