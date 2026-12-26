import Foundation

/// How loud one app plays. Session only: nothing is saved, so an app is never quiet for a reason nobody remembers.
struct AppVolume: Equatable, Sendable {
    var level: Double = 1
    var muted = false
    static let normal = AppVolume()
    /// Playing exactly as the app intends needs no tap.
    var isNormal: Bool { !muted && level >= 0.9995 }
    /// Hearing is roughly logarithmic: squaring the position makes half the slider sound about half as loud
    /// (-12 dB), where using it directly would leave most of the change in the bottom fifth.
    var gain: Float {
        guard !muted else { return 0 }
        guard level.isFinite else { return 1 }
        let position = min(1, max(0, level))
        return Float(position * position)
    }
}

/// Everything a tap is built from. A difference in any field means a new tap.
struct TapRequest: Equatable, Sendable {
    /// Marks the private output devices Thermo makes, so that device lists can leave them out.
    static let devicePrefix = "dev.thermo.private."
    let app: String
    let processes: [UInt32]
    let outputUID: String
    let outputRate: Double
}

/// One app's sound, replayed at a different volume. Stopping it gives the app its own output back.
protocol AppTap: AnyObject {
    func setGain(_ gain: Float)
    /// Grows while sound is being replayed; standing still while the app plays means the app cannot be heard.
    var renderedCycles: UInt64 { get }
    /// Whether anything but silence has come through.
    var heardSound: Bool { get }
    func stop()
}

struct TapHealth: Equatable, Sendable { let cycles: UInt64; let heardSound: Bool }

/// Owns every live tap, on one serial queue. Nothing else holds a tap, so closing the bench is
/// enough to be sure that every app has its own sound back.
final class TapBench: @unchecked Sendable {
    typealias Make = @Sendable (TapRequest, Float) throws -> any AppTap
    private let queue = DispatchQueue(label: "dev.thermo.displays.taps", qos: .userInitiated)
    private let make: Make
    private var taps: [String: any AppTap] = [:]
    private var closed = false
    init(make: @escaping Make) { self.make = make }

    func build(_ request: TapRequest, gain: Float, done: @escaping @Sendable (Error?) -> Void) {
        queue.async { [self] in
            // The old tap goes first: two at once would play the app twice.
            taps.removeValue(forKey: request.app)?.stop()
            guard !closed else { return done(CancellationError()) }
            do { taps[request.app] = try make(request, gain); done(nil) } catch { done(error) }
        }
    }
    func setGain(_ gain: Float, for app: String) { queue.async { [self] in taps[app]?.setGain(gain) } }
    func stop(_ app: String) { queue.async { [self] in taps.removeValue(forKey: app)?.stop() } }
    func health(_ done: @escaping @Sendable ([String: TapHealth]) -> Void) {
        queue.async { [self] in done(taps.mapValues { .init(cycles: $0.renderedCycles, heardSound: $0.heardSound) }) }
    }
    /// Stops every tap and refuses new ones.
    func close() async {
        await withCheckedContinuation { done in queue.async { [self] in closeNow(); done.resume() } }
    }
    /// For quitting. The wait is bounded: if the audio server hangs, macOS removes the taps when the process ends.
    func closeAndWait(_ seconds: TimeInterval = 2) {
        let finished = DispatchSemaphore(value: 0)
        queue.async { [self] in closeNow(); finished.signal() }
        _ = finished.wait(timeout: .now() + seconds)
    }
    private func closeNow() {
        closed = true
        for tap in taps.values { tap.stop() }
        taps = [:]
    }
}

enum TapStep: Equatable { case build(TapRequest, Float), gain(String, Float), stop(String) }

enum TapPlan {
    /// What has to change so that exactly the apps in `wanted` that are running have a tap.
    static func steps(wanted: [String: AppVolume], live: [String: TapRequest], snapshot: SoundSnapshot, paused: Set<String> = []) -> [TapStep] {
        var steps: [TapStep] = []
        let apps = Dictionary(snapshot.apps.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for id in Set(wanted.keys).union(live.keys).sorted() {
            guard let volume = wanted[id], !volume.isNormal, let app = apps[id], let output = snapshot.outputDevice else {
                if live[id] != nil { steps.append(.stop(id)) }
                continue
            }
            let request = TapRequest(app: id, processes: app.processes, outputUID: output.uid, outputRate: snapshot.outputRate)
            if live[id] == request { steps.append(.gain(id, volume.gain)) }
            else if paused.contains(id) { if live[id] != nil { steps.append(.stop(id)) } }
            else { steps.append(.build(request, volume.gain)) }
        }
        return steps
    }
}

/// Notices a tap that stopped replaying while its app still plays; the app would be silent.
struct StallWatch {
    let limit: TimeInterval
    private var seen: [String: (cycles: UInt64, since: TimeInterval)] = [:]
    init(limit: TimeInterval = 3) { self.limit = limit }

    mutating func stalled(_ app: String, cycles: UInt64, playing: Bool, now: TimeInterval) -> Bool {
        guard playing, let last = seen[app], last.cycles == cycles else { seen[app] = (cycles, now); return false }
        return now - last.since >= limit
    }
    mutating func forget(_ app: String) { seen[app] = nil }
    mutating func keep(_ apps: some Collection<String>) { seen = seen.filter { apps.contains($0.key) } }
}

/// macOS asks once before an app may process other apps' sound.
enum CaptureAccess: Equatable, Sendable {
    case granted, denied
    /// Not asked yet.
    case unknown
    /// This macOS does not say; only silence from the tap would show a refusal.
    case unreadable
}
protocol CaptureAuthority: Sendable {
    func status() -> CaptureAccess
    func request() async -> Bool
}

struct MacCaptureAuthority: CaptureAuthority {
    private static let library = "/System/Library/PrivateFrameworks/TCC.framework/TCC"
    private static let service = "kTCCServiceAudioCapture" as CFString
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
    private static let preflight = PrivateSymbol.find(library, "TCCAccessPreflight", as: Preflight.self)
    private static let ask = PrivateSymbol.find(library, "TCCAccessRequest", as: Request.self)

    func status() -> CaptureAccess {
        guard let preflight = Self.preflight, Self.ask != nil else { return .unreadable }
        switch preflight(Self.service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }
    func request() async -> Bool {
        guard let ask = Self.ask else { return true }
        return await withCheckedContinuation { done in ask(Self.service, nil) { done.resume(returning: $0) } }
    }
}
