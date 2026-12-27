import ModuleKit
import NativeFeatureAPI
import SwiftUI
import XCTest
@testable import DisplaysFeature
@testable import ThermoL10n

enum Fixture {
    static let devices = [
        SoundDevice(id: 10, uid: "speakers", name: "Speakers", kind: .builtIn, hasOutput: true, hasInput: false),
        SoundDevice(id: 11, uid: "headphones", name: "Headphones", kind: .bluetooth, hasOutput: true, hasInput: true),
    ]
    static func app(_ id: String, _ processes: [UInt32], playing: Bool = true) -> AudioApp { .init(id: id, name: id, path: nil, processes: processes, playing: playing) }
    static func snapshot(_ apps: [AudioApp], output: UInt32? = 10, rate: Double = 48_000) -> SoundSnapshot {
        .init(devices: devices, output: output, input: 11, outputRate: rate, apps: apps)
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
    func edit(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

private final class FakeHardware: DisplayHardware {
    let displays: [DisplayIdentity]
    let readings: Locked<[UInt32: DisplayReading]>
    let writes = Locked<[(DisplayControl, Double, UInt32)]>([]), accepts = Locked(true), reads = Locked(0), released = Locked(0)
    init(_ displays: [DisplayIdentity] = [], _ readings: [UInt32: DisplayReading] = [:]) { self.displays = displays; self.readings = .init(readings) }
    func online() -> [DisplayIdentity] { displays }
    func read(_ display: DisplayIdentity) -> DisplayReading { reads.edit { $0 += 1 }; return readings.value[display.id] ?? .init(problem: .noChannel) }
    func systemBrightness(_ id: UInt32) -> Double? { readings.value[id]?.levels[.brightness] }
    func write(_ control: DisplayControl, fraction: Double, to id: UInt32) -> Bool { writes.edit { $0.append((control, fraction, id)) }; return accepts.value }
    func release() { released.edit { $0 += 1 } }
}
private final class FakeSound: SoundSystem {
    let snapshot: Locked<SoundSnapshot>
    let watching = Locked(0), reads = Locked(0), chosen = Locked<[(UInt32, Bool)]>([]), accepts = Locked(true)
    init(_ snapshot: SoundSnapshot) { self.snapshot = .init(snapshot) }
    func read(apps: Bool) -> SoundSnapshot { reads.edit { $0 += 1 }; var s = snapshot.value; if !apps { s.apps = [] }; return s }
    func setDefault(_ id: UInt32, input: Bool) -> Bool { chosen.edit { $0.append((id, input)) }; return accepts.value }
    func watch(_ changed: @escaping @Sendable () -> Void) -> () -> Void { watching.edit { $0 += 1 }; return { [watching] in watching.edit { $0 -= 1 } } }
}
private final class FakeAuthority: CaptureAuthority {
    let state: Locked<CaptureAccess>, requests = Locked(0), answer: Bool, lags: Bool
    init(_ state: CaptureAccess, answer: Bool = true, lags: Bool = false) { self.state = .init(state); self.answer = answer; self.lags = lags }
    func status() -> CaptureAccess { state.value }
    func request() async -> Bool { requests.edit { $0 += 1 }; if !lags { state.value = answer ? .granted : .denied }; return answer }
}
/// Records every tap. An app is audible exactly when none of its taps is open.
private final class TapLog: @unchecked Sendable {
    final class Tap: AppTap, @unchecked Sendable {
        let request: TapRequest; let gains: Locked<[Float]>; let open = Locked(true), cycles = Locked<UInt64>(0), heard = Locked(false)
        init(_ request: TapRequest, _ gain: Float) { self.request = request; gains = .init([gain]) }
        func setGain(_ gain: Float) { gains.edit { $0.append(gain) } }
        var renderedCycles: UInt64 { cycles.value }
        var heardSound: Bool { heard.value }
        func stop() { open.value = false }
    }
    let taps = Locked<[Tap]>([]), fails = Locked(false), attempts = Locked(0), overlap = Locked(false)
    var open: [Tap] { taps.value.filter { $0.open.value } }
    func make(_ request: TapRequest, _ gain: Float) throws -> any AppTap {
        attempts.edit { $0 += 1 }
        if open.contains(where: { $0.request.app == request.app }) { overlap.value = true }
        if fails.value { throw TapFailure(step: "test", status: -1) }
        let tap = Tap(request, gain); taps.edit { $0.append(tap) }; return tap
    }
}

@MainActor final class DisplaysModelTests: XCTestCase {
    private let clock = Locked<TimeInterval>(1000)
    private func model(_ hardware: FakeHardware = .init(), _ sound: FakeSound = .init(Fixture.snapshot([Fixture.app("music", [1])])), _ authority: FakeAuthority = .init(.granted),
                       _ log: TapLog = .init(), supported: Bool = true, running: Bool = true, realClock: Bool = false, enabled: @escaping () -> Bool = { true }) -> DisplaysModel {
        var services = DisplaysModel.Services(hardware: hardware, sound: sound, authority: authority, makeTap: { try log.make($0, $1) }, appVolumesSupported: supported,
                                              screenNames: { [1: "Dell"] }, isRunning: { _ in running }, pollInterval: 3600, writeInterval: 0.02)
        if !realClock { let clock = clock; services.now = { clock.value } }
        return DisplaysModel(enabled: enabled, services: services)
    }
    private func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ check: () -> Bool) async {
        for _ in 0..<400 { if check() { return }; try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTFail("never happened: " + what, file: file, line: line)
    }
    private let page = UUID()
    private func opened(_ m: DisplaysModel) async { m.setVisible(true, owner: page); await eventually("page read") { m.sound != nil && m.displays != nil && !m.readingDisplays } }
    private func close(_ m: DisplaysModel) async { m.stopFeature(); await m.finishFeatureStop() }

    // MARK: Cost

    func testSwitchedOffFeatureTouchesNothing() async {
        let hardware = FakeHardware(), sound = FakeSound(.init()), authority = FakeAuthority(.unknown), log = TapLog()
        let m = model(hardware, sound, authority, log, enabled: { false })
        m.setVisible(true, owner: page); m.refreshDisplays(); m.refreshSound(); m.tick(); m.setVolume(0.2, app: "music"); m.requestAccess(); m.didWake()
        await m.work.finish()
        XCTAssertEqual(hardware.reads.value + sound.reads.value + sound.watching.value + authority.requests.value + log.attempts.value, 0)
        XCTAssertFalse(m.samplingActive)
    }
    func testOpeningThePageNeverAsksForAccessOrTapsAndClosingItLeavesNothingRunning() async {
        let sound = FakeSound(Fixture.snapshot([Fixture.app("music", [1])])), authority = FakeAuthority(.unknown), log = TapLog()
        let m = model(.init(), sound, authority, log)
        await opened(m)
        XCTAssertTrue(m.samplingActive); XCTAssertEqual(sound.watching.value, 1)
        m.setVolume(0.2, app: "music"); m.toggleMute("music")
        XCTAssertTrue(m.volumes.isEmpty, "nothing changes before access is granted")
        m.setVisible(false, owner: page)
        XCTAssertFalse(m.samplingActive); XCTAssertEqual(sound.watching.value, 0)
        XCTAssertEqual(authority.requests.value, 0); XCTAssertEqual(log.attempts.value, 0)
        await close(m)
    }

    // MARK: Displays

    func testDisplaysShowLevelsOrTheReason() async {
        let hardware = FakeHardware([.init(id: 1, name: "", builtIn: false), .init(id: 2, name: "", builtIn: true)],
                                    [1: .init(levels: [.brightness: 0.4, .volume: 0.1]), 2: .init(method: .system, problem: .builtInUnavailable)])
        let m = model(hardware); await opened(m)
        XCTAssertEqual(m.displays?.map(DisplaysModel.name).first, "Dell")
        XCTAssertEqual(m.displays?[0].reading?.levels, [.brightness: 0.4, .volume: 0.1]); XCTAssertEqual(m.displays?[1].reading?.problem, .builtInUnavailable)
        m.setLevel(.contrast, 0.5, display: 1); m.setLevel(.brightness, 0.5, display: 2); m.setLevel(.brightness, 0.5, display: 99)
        await m.work.finish()
        XCTAssertTrue(hardware.writes.value.isEmpty, "a control the monitor does not have is never written")
        for problem in [DisplayReading.Problem.noChannel, .silent, .noControls, .builtInUnavailable] { XCTAssertFalse(DisplaysPage.explanation(problem).isEmpty) }
        await close(m); XCTAssertEqual(hardware.released.value, 1)
    }
    func testADragSendsFewWritesInOrderAndEndsOnTheLastValue() async {
        let hardware = FakeHardware([.init(id: 1, name: "", builtIn: false)], [1: .init(levels: [.brightness: 0.4])])
        let m = model(hardware, realClock: true); await opened(m)
        for step in 0...100 { m.setLevel(.brightness, Double(step) / 100, display: 1) }
        XCTAssertEqual(m.displays?[0].reading?.levels[.brightness], 1, "the slider follows at once")
        await eventually("last value") { hardware.writes.value.last?.1 == 1 }
        await m.work.finish()
        XCTAssertLessThanOrEqual(hardware.writes.value.count, 2)
        await close(m)
    }
    func testARefusedWriteIsReportedAndTheRealLevelComesBack() async {
        let hardware = FakeHardware([.init(id: 1, name: "", builtIn: false)], [1: .init(levels: [.brightness: 0.4])])
        hardware.accepts.value = false
        let m = model(hardware, realClock: true); await opened(m)
        m.setLevel(.brightness, 0.9, display: 1)
        await eventually("level restored") { m.displays?[0].reading?.levels[.brightness] == 0.4 }
        XCTAssertNotNil(m.actionError)
        await close(m)
    }

    // MARK: Devices

    func testChoosingDevicesReportsAFailure() async {
        let sound = FakeSound(Fixture.snapshot([])), m = model(.init(), sound); await opened(m)
        m.select(Fixture.devices[1], input: true); await eventually("chosen") { sound.chosen.value.count == 1 }
        XCTAssertEqual(sound.chosen.value[0].0, 11); XCTAssertTrue(sound.chosen.value[0].1)
        await m.work.finish(); XCTAssertNil(m.actionError)
        sound.accepts.value = false; m.select(Fixture.devices[1], input: false)
        await eventually("error") { m.actionError != nil }
        await close(m)
    }

    // MARK: Tap lifecycle

    func testAccessIsRequestedOnceByTheButtonAndARefusalIsShown() async {
        let authority = FakeAuthority(.unknown, answer: false), m = model(.init(), .init(Fixture.snapshot([])), authority); await opened(m)
        m.requestAccess(); m.requestAccess()
        await eventually("answer") { m.access == .denied && !m.askingAccess }
        XCTAssertEqual(authority.requests.value, 1); XCTAssertFalse(m.canAdjustApps)
        await close(m)
    }
    func testAYesHoldsWhileTheStatusCallStillLagsBehind() async {
        let log = TapLog(), m = model(.init(), .init(Fixture.snapshot([Fixture.app("music", [1])])), .init(.unknown, lags: true), log); await opened(m)
        m.requestAccess(); await eventually("granted") { m.canAdjustApps }
        m.toggleMute("music"); m.refreshSound(); await m.work.finish()
        await eventually("tap") { log.open.count == 1 }
        XCTAssertTrue(m.canAdjustApps); XCTAssertNil(m.actionError)
        await close(m)
    }
    func testIdleBackgroundServicesAreLeftOutUnlessChanged() async {
        let service = { (playing: Bool) in AudioApp(id: "agent", name: "agent", path: nil, processes: [7], playing: playing, background: true) }
        let sound = FakeSound(Fixture.snapshot([Fixture.app("music", [1], playing: false), service(false)])), m = model(.init(), sound); await opened(m)
        XCTAssertEqual(m.apps.map(\.id), ["music"])
        sound.snapshot.value = Fixture.snapshot([service(true)]); m.refreshSound(); await eventually("shown") { m.apps.map(\.id) == ["agent"] }
        m.toggleMute("agent"); sound.snapshot.value = Fixture.snapshot([service(false)]); m.refreshSound(); await m.work.finish()
        XCTAssertEqual(m.apps.map(\.id), ["agent"], "a changed one must stay reachable")
        await close(m)
    }
    func testOneTapPerChangedAppFollowsTheSliderAndGoesAtFullVolume() async {
        let log = TapLog(), sound = FakeSound(Fixture.snapshot([Fixture.app("music", [1]), Fixture.app("chat", [2])]))
        let m = model(.init(), sound, .init(.granted), log); await opened(m)
        m.setVolume(0.5, app: "music"); await eventually("tap") { log.open.count == 1 }
        XCTAssertEqual(log.open[0].request.app, "music"); XCTAssertEqual(log.open[0].gains.value, [0.25])
        m.toggleMute("music"); await eventually("muted") { log.open.first?.gains.value.last == 0 }
        m.setVolume(0.2, app: "music"); XCTAssertFalse(m.volume("music").muted, "moving the slider unmutes")
        XCTAssertEqual(log.attempts.value, 1, "volume changes reuse the tap")
        m.setVolume(1, app: "music"); await eventually("released") { log.open.isEmpty }
        XCTAssertTrue(m.volumes.isEmpty); XCTAssertTrue(m.liveTaps.isEmpty)
        await close(m)
    }
    func testChangedAppsKeepWorkingWithThePageClosedAndResetEndsAllWork() async {
        let log = TapLog(), sound = FakeSound(Fixture.snapshot([Fixture.app("music", [1])])), m = model(.init(), sound, .init(.granted), log); await opened(m)
        m.toggleMute("music"); await eventually("tap") { log.open.count == 1 }
        m.setVisible(false, owner: page); XCTAssertTrue(m.samplingActive, "a silenced app must be watched")
        m.resetApps(); await eventually("released") { log.open.isEmpty }
        XCTAssertFalse(m.samplingActive); XCTAssertEqual(sound.watching.value, 0)
        await close(m)
    }
    func testNewOutputRebuildsWithoutPlayingTwice() async {
        let log = TapLog(), sound = FakeSound(Fixture.snapshot([Fixture.app("music", [1])])), m = model(.init(), sound, .init(.granted), log); await opened(m)
        m.setVolume(0.5, app: "music"); await eventually("tap") { log.open.count == 1 }
        sound.snapshot.value = Fixture.snapshot([Fixture.app("music", [1])], output: 11); m.refreshSound()
        await eventually("moved") { log.open.first?.request.outputUID == "headphones" }
        XCTAssertEqual(log.open.count, 1); XCTAssertFalse(log.overlap.value)
        m.didWake(); await eventually("rebuilt after sleep") { log.attempts.value == 3 && log.open.count == 1 }
        XCTAssertFalse(log.overlap.value)
        await close(m)
    }
    func testAnAppThatQuitIsForgotten() async {
        let log = TapLog(), sound = FakeSound(Fixture.snapshot([Fixture.app("music", [1])])), m = model(.init(), sound, .init(.granted), log, running: false); await opened(m)
        m.toggleMute("music"); await eventually("tap") { log.open.count == 1 }
        sound.snapshot.value = Fixture.snapshot([]); m.refreshSound()
        await eventually("forgotten") { m.volumes.isEmpty && log.open.isEmpty }
        sound.snapshot.value = Fixture.snapshot([Fixture.app("music", [9])]); m.refreshSound(); await m.work.finish()
        XCTAssertTrue(log.open.isEmpty, "it starts again at its normal volume")
        await close(m)
    }
    func testFailedTapsEndAtNormalVolumeWithAMessage() async {
        let log = TapLog(); log.fails.value = true
        let m = model(.init(), .init(Fixture.snapshot([Fixture.app("music", [1])])), .init(.granted), log); await opened(m)
        m.setVolume(0.5, app: "music")
        for attempt in 1...DisplaysModel.maximumTries {
            await eventually("try \(attempt)") { log.attempts.value == attempt && m.liveTaps.isEmpty }
            m.tick()
        }
        await eventually("gave up") { m.volumes.isEmpty && m.actionError != nil }
        await m.work.finish(); XCTAssertEqual(log.attempts.value, DisplaysModel.maximumTries)
        await close(m)
    }
    func testAStalledTapIsReplacedAndFinallyGivenUp() async {
        let log = TapLog(), m = model(.init(), .init(Fixture.snapshot([Fixture.app("music", [1])])), .init(.granted), log); await opened(m)
        m.setVolume(0.5, app: "music"); await eventually("tap") { log.open.count == 1 }
        for _ in 0..<20 where !m.volumes.isEmpty {
            clock.edit { $0 += 2 }
            let reads = m.services.sound as! FakeSound, before = reads.reads.value
            m.tick(); await eventually("checked") { reads.reads.value > before }
            await m.work.finish()
        }
        await eventually("audible again") { log.open.isEmpty && m.volumes.isEmpty }
        XCTAssertEqual(log.attempts.value, DisplaysModel.maximumTries); XCTAssertNotNil(m.actionError)
        await close(m)
    }
    func testAnAppThatOnlySendsSilenceIsPointedOutAndLeftAlone() async {
        let log = TapLog(), sound = FakeSound(Fixture.snapshot([Fixture.app("music", [1])])), m = model(.init(), sound, .init(.granted), log); await opened(m)
        m.setVolume(0.5, app: "music"); await eventually("tap") { log.open.count == 1 }
        func pass() async {
            log.open.forEach { $0.cycles.edit { $0 += 100 } }
            clock.edit { $0 += 2 }
            let before = sound.reads.value
            m.tick(); await eventually("checked") { sound.reads.value > before }
            await m.work.finish()
        }
        for _ in 0..<4 { await pass() }
        await eventually("pointed out") { m.quiet == ["music"] }
        XCTAssertEqual(log.open.count, 1); XCTAssertEqual(m.volume("music").level, 0.5); XCTAssertNil(m.actionError)
        log.open.forEach { $0.heard.value = true }
        await pass(); await eventually("heard") { m.quiet.isEmpty }
        m.reset("music"); await eventually("reset") { log.open.isEmpty }
        XCTAssertTrue(m.quiet.isEmpty)
        await close(m)
    }
    func testLosingAccessRestoresEveryApp() async {
        let log = TapLog(), authority = FakeAuthority(.granted), m = model(.init(), .init(Fixture.snapshot([Fixture.app("a", [1]), Fixture.app("b", [2])])), authority, log); await opened(m)
        m.toggleMute("a"); m.setVolume(0.3, app: "b"); await eventually("taps") { log.open.count == 2 }
        authority.state.value = .denied; m.tick()
        await eventually("restored") { log.open.isEmpty && m.volumes.isEmpty && m.actionError != nil }
        await close(m)
    }
    func testWhenAccessCannotBeReadSilenceRestoresTheApp() async {
        let log = TapLog(), sound = FakeSound(Fixture.snapshot([Fixture.app("music", [1])])), m = model(.init(), sound, .init(.unreadable), log); await opened(m)
        m.setVolume(0.5, app: "music"); XCTAssertTrue(m.volumes.isEmpty)
        m.requestAccess(); m.setVolume(0.5, app: "music"); await eventually("tap") { log.open.count == 1 }
        for _ in 0..<4 where !m.volumes.isEmpty {
            log.taps.value.forEach { $0.cycles.edit { $0 += 100 } }
            clock.edit { $0 += 2 }
            let before = sound.reads.value
            m.tick(); await eventually("checked") { sound.reads.value > before }
            await m.work.finish()
        }
        await eventually("restored") { log.open.isEmpty && m.volumes.isEmpty }
        XCTAssertFalse(m.canAdjustApps)
        await close(m)
    }
    func testSwitchingOffAndQuittingLeaveNoTapEvenWhenOneIsStillBeingMade() async {
        for quitting in [true, false] {
            let log = TapLog(), sound = FakeSound(Fixture.snapshot([Fixture.app("a", [1]), Fixture.app("b", [2])])), m = model(.init(), sound, .init(.granted), log); await opened(m)
            m.toggleMute("a"); await eventually("tap") { log.open.count == 1 }
            m.toggleMute("b")
            if quitting { m.shutdown() } else { await close(m) }
            XCTAssertTrue(log.open.isEmpty); XCTAssertTrue(m.volumes.isEmpty)
            m.setVolume(0.1, app: "a"); m.didWake(); m.refreshSound(); m.tick()
            XCTAssertTrue(log.open.isEmpty); XCTAssertFalse(m.samplingActive); XCTAssertEqual(sound.watching.value, 0)
        }
    }
    func testOlderSystemsNeverReachTheAppVolumePath() async {
        let log = TapLog(), authority = FakeAuthority(.granted), m = model(.init(), .init(Fixture.snapshot([Fixture.app("music", [1])])), authority, log, supported: false); await opened(m)
        m.setVolume(0.5, app: "music"); m.requestAccess()
        XCTAssertTrue(m.apps.isEmpty); XCTAssertFalse(m.canAdjustApps); XCTAssertEqual(authority.requests.value + log.attempts.value, 0)
        await close(m)
    }

    // MARK: Module

    func testSessionStaysColdUntilItsPageOpensAndComesBackFreshAfterBeingSwitchedOff() async throws {
        let manifest = BuiltinModuleManifests.displays, log = TapLog()
        var models: [DisplaysModel] = []
        let definition = NativeFeatureDefinition(manifest: manifest, makeSession: { availability in
            DisplaysSession(availability: availability, makeModel: { gate in let m = self.model(.init(), .init(Fixture.snapshot([Fixture.app("music", [1])])), .init(.granted), log, enabled: gate); models.append(m); return m })
        })
        let store = NativeFeatureStore(definitions: [definition], enabled: { _ in true }), route = NativeFeatureRoute(manifest.id, "home")
        XCTAssertNil(store.page(.init(manifest.id, "nope"))); XCTAssertTrue(models.isEmpty)
        XCTAssertNotNil(store.page(route)); let first = try XCTUnwrap(models.first)
        await opened(first); first.toggleMute("music"); await eventually("tap") { log.open.count == 1 }
        XCTAssertNil(store.quitBlocker())
        if let drain = try store.prepareStop(manifest.id) { await drain.finish() }
        XCTAssertTrue(log.open.isEmpty); XCTAssertFalse(store.status(manifest.id).modelLoaded)
        XCTAssertNotNil(store.page(route)); XCTAssertEqual(models.count, 2)
        await opened(models[1]); models[1].toggleMute("music"); await eventually("tap") { log.open.count == 1 }
        store.shutdown(manifest.id); XCTAssertTrue(log.open.isEmpty, "quitting restores the app before returning")
    }

    func testEveryTextOnThePageHasAChineseTranslation() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/DisplaysFeature")
        let pattern = try NSRegularExpression(pattern: #"\btr\("((?:[^"\\]|\\.)*)""#)
        var keys = Set(BuiltinModuleManifests.displays.entries.map(\.title) + [BuiltinModuleManifests.displays.name, BuiltinModuleManifests.displays.summary] + DisplaysFeature.registration().permissionDescriptions)
        for file in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) { keys.insert(String(text[Range(match.range(at: 1), in: text)!])) }
        }
        XCTAssertGreaterThan(keys.count, 40)
        XCTAssertEqual(keys.filter { zhHansWithMenuBar[$0] == nil }.sorted(), [])
    }
}
