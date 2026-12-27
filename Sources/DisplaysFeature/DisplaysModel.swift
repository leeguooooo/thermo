import AppKit
import Foundation
import NativeFeatureAPI
import ThermoL10n
import ThermoUI

/// Display hardware behind one serial queue: messages to monitors must not overlap, and each one blocks for a while.
final class DisplayBus: Sendable {
    private let queue = DispatchQueue(label: "dev.thermo.displays.bus", qos: .userInitiated)
    private let hardware: any DisplayHardware
    init(_ hardware: any DisplayHardware) { self.hardware = hardware }
    func run<T: Sendable>(_ body: @escaping @Sendable (any DisplayHardware) -> T) async -> T {
        await withCheckedContinuation { done in queue.async { [hardware] in done.resume(returning: body(hardware)) } }
    }
}

struct DisplayState: Equatable, Identifiable {
    var display: DisplayIdentity
    /// nil while the first answer is awaited.
    var reading: DisplayReading?
    var id: UInt32 { display.id }
}

/// Displays, sound devices and app volumes. Nothing runs until the page opens. After it closes, work goes on only
/// while an app's volume is changed, because that is what keeps the change (and the app) audible.
@MainActor
final class DisplaysModel: ObservableObject {
    struct Services {
        var hardware: any DisplayHardware = MacDisplayHardware()
        var sound: any SoundSystem = MacSoundSystem()
        var authority: any CaptureAuthority = MacCaptureAuthority()
        var makeTap: TapBench.Make = { request, gain in
            guard #available(macOS 14.4, *) else { throw TapFailure(step: "version", status: -1) }
            return try ProcessTap(request, gain: gain)
        }
        var appVolumesSupported: Bool = { if #available(macOS 14.4, *) { return true } else { return false } }()
        var screenNames: @MainActor () -> [UInt32: String] = {
            Dictionary(NSScreen.screens.compactMap { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, screen.localizedName) }
            }, uniquingKeysWith: { a, _ in a })
        }
        var isRunning: @MainActor (String) -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
        var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var pollInterval: TimeInterval = 2
        var writeInterval: TimeInterval = 0.1
    }
    struct LevelKey: Hashable { let display: UInt32; let control: DisplayControl }
    /// Failures this close together count as one problem.
    static let maximumTries = 3, failureWindow: TimeInterval = 20

    @Published private(set) var displays: [DisplayState]?
    @Published private(set) var sound: SoundSnapshot?
    /// Only apps the person changed.
    @Published private(set) var volumes: [String: AppVolume] = [:]
    /// Changed apps that play while nothing but silence has reached their tap. Either the app really is silent or
    /// its sound got lost; only the person listening can tell, so the page says so and changes nothing.
    @Published private(set) var quiet = Set<String>()
    @Published private(set) var access: CaptureAccess = .unknown
    @Published private(set) var askingAccess = false
    @Published private(set) var readingDisplays = false
    @Published var actionError: String?

    let work = FeatureTasks()
    let services: Services
    private let bus: DisplayBus
    private let bench: TapBench
    private var visibility = SamplingLeases()
    private var timer: Timer?
    private var stopWatching: (() -> Void)?
    private var screenObserver: NSObjectProtocol?
    private var screensChanged = false, displaysAgain = false
    private var throttle: WriteThrottle<LevelKey, Double>
    private var pumping = false
    private var edits: [LevelKey: TimeInterval] = [:]
    private var readingSound = false, soundAgain = false
    private var live: [String: TapRequest] = [:]
    private var tokens: [String: UUID] = [:]
    private var known: [String: AudioApp] = [:]
    private var failures: [String: (count: Int, last: TimeInterval)] = [:]
    private var paused = Set<String>()
    private var stalls = StallWatch(), silence = StallWatch()
    /// Stands in for a permission macOS will not report: the person read the explanation and agreed.
    private var agreed = false
    /// macOS answered yes in this session; its status call may lag behind and still say "not asked".
    private var allowed = false

    init(enabled: @escaping () -> Bool = { true }, services: Services = .init()) {
        self.services = services
        bus = DisplayBus(services.hardware)
        bench = TapBench(make: services.makeTap)
        throttle = .init(interval: services.writeInterval)
        work.enabled = enabled
    }

    var samplingActive: Bool { timer != nil }
    var liveTaps: Set<String> { Set(live.keys) }

    // MARK: Visibility

    func setVisible(_ active: Bool, owner: UUID) {
        guard work.acceptsWork else { return }
        let before = visibility.active
        visibility.set(owner, active: active)
        guard visibility.active != before else { return }
        if visibility.active {
            screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensDidChange() }
            }
            refreshDisplays()
            refreshSound()
        } else { stopObservingScreens() }
        updateMonitoring()
    }

    func retireVisibility() {
        visibility = SamplingLeases()
        stopObservingScreens()
        updateMonitoring()
    }

    private func stopObservingScreens() {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
    }

    private func updateMonitoring() {
        let needed = work.acceptsWork && (visibility.active || !volumes.isEmpty)
        if needed, timer == nil {
            stopWatching = services.sound.watch { [weak self] in Task { @MainActor in self?.refreshSound() } }
            timer = Timer.scheduledTimer(withTimeInterval: services.pollInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            timer?.tolerance = services.pollInterval / 5
        } else if !needed, timer != nil {
            timer?.invalidate(); timer = nil
            stopWatching?(); stopWatching = nil
        }
    }

    func tick() {
        guard work.acceptsWork else { return }
        if visibility.active { refreshSystemBrightness() }
        guard !live.isEmpty else {
            if visibility.active || !volumes.isEmpty { refreshSound(retry: true) }
            return
        }
        bench.health { [weak self] health in Task { @MainActor in self?.readSound(health: health, retry: true) } }
    }

    // MARK: Displays

    private func screensDidChange() {
        guard work.acceptsWork, !screensChanged else { return }
        screensChanged = true
        // A monitor answers only some time after macOS reports it.
        work.runOnMain { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self?.screensChanged = false
            if self?.visibility.active == true { self?.refreshDisplays() }
        }
    }

    func refreshDisplays() {
        guard work.acceptsWork else { return }
        guard !readingDisplays else { displaysAgain = true; return }
        readingDisplays = true
        let started = services.now(), names = services.screenNames(), bus = bus
        work.runOnMain { [weak self] in
            defer { self?.finishedReadingDisplays() }
            var found = await bus.run { $0.online() }
            for i in found.indices { found[i].name = names[found[i].id] ?? "" }
            guard let model = self, model.work.acceptsWork else { return }
            let old = Dictionary((model.displays ?? []).map { ($0.id, $0.reading) }, uniquingKeysWith: { a, _ in a })
            model.displays = found.map { .init(display: $0, reading: old[$0.id] ?? nil) }
            for display in found {
                let reading = await bus.run { $0.read(display) }
                guard model.work.acceptsWork else { return }
                model.apply(reading, to: display.id, since: started)
            }
        }
    }

    private func finishedReadingDisplays() {
        readingDisplays = false
        let again = displaysAgain
        displaysAgain = false
        if again, visibility.active { refreshDisplays() }
    }

    private func apply(_ reading: DisplayReading, to id: UInt32, since started: TimeInterval) {
        guard let index = displays?.firstIndex(where: { $0.id == id }) else { return }
        var reading = reading
        // A slider moved during the read is newer than the answer.
        for control in reading.levels.keys where (edits[.init(display: id, control: control)] ?? -.infinity) >= started {
            if let level = displays?[index].reading?.levels[control] { reading.levels[control] = level }
        }
        if displays?[index].reading != reading { displays?[index].reading = reading }
    }

    /// The brightness keys and ambient light move this level too.
    private func refreshSystemBrightness() {
        let ids = (displays ?? []).filter { $0.reading?.method == .system && $0.reading?.levels[.brightness] != nil }.map(\.id)
        guard !ids.isEmpty, !readingDisplays, !pumping else { return }
        let started = services.now(), bus = bus
        work.runOnMain { [weak self] in
            let levels = await bus.run { hardware in ids.reduce(into: [UInt32: Double]()) { $0[$1] = hardware.systemBrightness($1) } }
            guard let model = self, model.work.acceptsWork else { return }
            for (id, level) in levels { model.apply(.init(method: .system, levels: [.brightness: level]), to: id, since: started - 1) }
        }
    }

    func setLevel(_ control: DisplayControl, _ fraction: Double, display id: UInt32) {
        guard work.acceptsWork, fraction.isFinite, let index = displays?.firstIndex(where: { $0.id == id }),
              displays?[index].reading?.levels[control] != nil else { return }
        let level = min(1, max(0, fraction)), key = LevelKey(display: id, control: control)
        displays?[index].reading?.levels[control] = level
        edits[key] = services.now()
        throttle.offer(key, level)
        pump()
    }

    private func pump() {
        guard !pumping else { return }
        pumping = true
        let bus = bus
        work.runOnMain { [weak self] in
            defer { self?.pumping = false }
            while let model = self, model.work.acceptsWork, !Task.isCancelled {
                // A read reopens the channels, so writes wait for it.
                if model.readingDisplays { try? await Task.sleep(nanoseconds: 50_000_000); continue }
                switch model.throttle.next(now: model.services.now()) {
                case .idle: return
                case let .wait(seconds): try? await Task.sleep(nanoseconds: UInt64(max(0.001, seconds) * 1_000_000_000))
                case let .send(key, level):
                    let accepted = await bus.run { $0.write(key.control, fraction: level, to: key.display) }
                    if !accepted { model.writeFailed(key.display) }
                }
            }
        }
    }

    private func writeFailed(_ id: UInt32) {
        guard work.acceptsWork else { return }
        actionError = tr("%1$@ did not accept the change.", displays?.first { $0.id == id }.map(Self.name) ?? tr("Display"))
        edits = edits.filter { $0.key.display != id }
        refreshDisplays()
    }

    static func name(_ state: DisplayState) -> String {
        if !state.display.name.isEmpty { return state.display.name }
        return state.display.builtIn ? tr("Built-in display") : tr("Display")
    }

    // MARK: Sound devices

    func refreshSound(retry: Bool = false) { readSound(health: nil, retry: retry) }

    private func readSound(health: [String: TapHealth]?, retry: Bool) {
        guard work.acceptsWork else { return }
        guard !readingSound else { soundAgain = true; return }
        readingSound = true
        let system = services.sound, authority = services.authority, apps = services.appVolumesSupported
        work.run(priority: .utility, onSkipped: { [weak self] in self?.readingSound = false }) { [weak self] in
            let snapshot = system.read(apps: apps), access = apps ? authority.status() : .unknown
            await self?.apply(snapshot, access: access, health: health, retry: retry)
        }
    }

    private func apply(_ snapshot: SoundSnapshot, access: CaptureAccess, health: [String: TapHealth]?, retry: Bool) {
        readingSound = false
        guard work.acceptsWork else { return }
        let access = access == .unknown && allowed ? CaptureAccess.granted : access
        if sound != snapshot { sound = snapshot }
        if self.access != access { self.access = access }
        for app in snapshot.apps { known[app.id] = app }
        let present = Set(snapshot.apps.map(\.id))
        // An app that quit starts again at its normal volume.
        for id in volumes.keys where !present.contains(id) && !services.isRunning(id) { forget(id) }
        known = known.filter { present.contains($0.key) || volumes[$0.key] != nil }
        if !volumes.isEmpty, !canAdjustApps {
            // Without the permission a tap delivers silence, so nothing may stay tapped.
            resetApps()
            actionError = tr("Thermo may no longer process app sound. Every app is back to its normal volume.")
        }
        if let health { judge(health) }
        if retry { paused = [] }
        reconcile()
        updateMonitoring()
        if soundAgain { soundAgain = false; refreshSound() }
    }

    func select(_ device: SoundDevice, input: Bool) {
        guard work.acceptsWork else { return }
        let system = services.sound
        work.run(priority: .userInitiated) { [weak self] in
            let ok = system.setDefault(device.id, input: input)
            await self?.selected(device, ok: ok)
        }
    }
    private func selected(_ device: SoundDevice, ok: Bool) {
        guard work.acceptsWork else { return }
        if !ok { actionError = tr("Could not switch to %1$@.", device.name) }
        refreshSound()
    }

    // MARK: App volumes

    var canAdjustApps: Bool {
        guard services.appVolumesSupported else { return false }
        return access == .granted || (access == .unreadable && agreed)
    }

    /// Apps with sound open now, and changed ones that closed it for the moment. Background services show only while they play.
    var apps: [AudioApp] {
        let all = sound?.apps ?? [], ids = Set(all.map(\.id))
        let present = all.filter { !$0.background || $0.playing || volumes[$0.id] != nil }
        let waiting = volumes.keys.filter { !ids.contains($0) }.compactMap { known[$0] }.map { app in var app = app; app.playing = false; return app }
        return (present + waiting).sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
    }
    func volume(_ app: String) -> AppVolume { volumes[app] ?? .normal }

    /// Called from the button under the explanation; macOS shows its own question next.
    func requestAccess() {
        guard work.acceptsWork, services.appVolumesSupported, !askingAccess else { return }
        if access == .unreadable { agreed = true; objectWillChange.send(); return }
        askingAccess = true
        let authority = services.authority
        // Outside `work`: switching the feature off must not wait for an open system question.
        Task { [weak self] in
            let allowed = await authority.request()
            guard let model = self else { return }
            model.allowed = allowed
            model.askingAccess = false
            guard model.work.acceptsWork else { return }
            model.access = allowed ? .granted : .denied
        }
    }

    func setVolume(_ level: Double, app: String) {
        guard level.isFinite else { return }
        // Moving the slider is also how people expect to unmute.
        change(app) { $0.level = min(1, max(0, level)); if level > 0 { $0.muted = false } }
    }
    func toggleMute(_ app: String) { change(app) { $0.muted.toggle() } }
    func reset(_ app: String) { change(app) { $0 = .normal } }

    private func change(_ app: String, _ edit: (inout AppVolume) -> Void) {
        guard work.acceptsWork, canAdjustApps, known[app] != nil else { return }
        var volume = self.volume(app)
        edit(&volume)
        volumes[app] = volume.isNormal ? nil : volume
        reconcile()
        updateMonitoring()
    }

    func resetApps() {
        volumes = [:]; failures = [:]; paused = []
        reconcile()
        updateMonitoring()
    }

    private func forget(_ id: String) { volumes[id] = nil; failures[id] = nil; paused.remove(id) }

    private func reconcile() {
        guard let sound else { return }
        for step in TapPlan.steps(wanted: volumes, live: live, snapshot: sound, paused: paused) {
            switch step {
            case let .stop(id): drop(id)
            case let .gain(id, gain): bench.setGain(gain, for: id)
            case let .build(request, gain):
                let id = request.app, token = UUID()
                live[id] = request; tokens[id] = token
                stalls.forget(id); silence.forget(id)
                bench.build(request, gain: gain) { [weak self] error in
                    guard let error else { return }
                    Task { @MainActor in self?.buildFailed(id, token: token, error: error) }
                }
            }
        }
    }

    private func drop(_ id: String) {
        bench.stop(id)
        live[id] = nil; tokens[id] = nil
        stalls.forget(id); silence.forget(id)
        if quiet.contains(id) { quiet.remove(id) }
    }

    private func buildFailed(_ id: String, token: UUID, error: Error) {
        guard work.acceptsWork, tokens[id] == token else { return }
        live[id] = nil; tokens[id] = nil
        paused.insert(id)
        failed(id)
    }

    /// The app already plays normally at this point; after a few tries the page says so instead of showing a level that does nothing.
    private func failed(_ id: String) {
        let now = services.now()
        let count = failures[id].map { now - $0.last < Self.failureWindow ? $0.count + 1 : 1 } ?? 1
        failures[id] = (count, now)
        guard count >= Self.maximumTries else { return }
        forget(id)
        actionError = tr("Could not change the volume of %1$@ on this output. It plays at its normal volume.", known[id]?.name ?? id)
        updateMonitoring()
    }

    private func judge(_ health: [String: TapHealth]) {
        let now = services.now(), playing = Set((sound?.apps ?? []).filter(\.playing).map(\.id))
        stalls.keep(live.keys); silence.keep(live.keys)
        var quiet = Set<String>()
        defer { quiet.formIntersection(live.keys); if self.quiet != quiet { self.quiet = quiet } }
        for id in live.keys.sorted() {
            guard let state = health[id] else { continue }
            let silent = silence.stalled(id, cycles: state.heardSound ? state.cycles : 0, playing: playing.contains(id), now: now)
            if silent, !state.heardSound { quiet.insert(id) }
            if access == .unreadable, silent {
                agreed = false
                resetApps()
                actionError = tr("No sound came through, so every app is back to its normal volume. Check that Thermo is allowed to record system audio in System Settings.")
                return
            }
            if stalls.stalled(id, cycles: state.cycles, playing: playing.contains(id), now: now) {
                drop(id)
                failed(id)
            }
        }
    }

    /// Output devices often come back changed after sleep; a tap made before it may stay silent.
    func didWake() {
        guard work.acceptsWork, !volumes.isEmpty else { return }
        for id in Array(live.keys) { drop(id) }
        refreshSound(retry: true)
    }

    // MARK: End

    func stopFeature() {
        // First the apps: they must be audible whatever happens next.
        for id in Array(live.keys) { drop(id) }
        volumes = [:]
        work.stop()
        retireVisibility()
        throttle.removeAll()
    }
    func finishFeatureStop() async {
        await bench.close()
        await work.finish()
        await bus.run { $0.release() }
        displays = nil; sound = nil; access = .unknown; actionError = nil; known = [:]; failures = [:]; paused = []; edits = [:]; agreed = false
    }
    /// Quitting: returns once every app has its own sound back.
    func shutdown() {
        stopFeature()
        bench.closeAndWait()
    }
}
