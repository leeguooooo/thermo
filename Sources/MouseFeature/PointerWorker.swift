import Foundation
import CoreGraphics

enum PointerState: Equatable {
    case idle, starting, active, needsAccess, unavailable, interrupted
}

struct ButtonSequence {
    private var held: Set<Int64> = []
    mutating func handle(_ type: CGEventType, number: Int64, action: SideAction,
                         invoke: (SideAction) -> Bool) -> Bool {
        guard number == 3 || number == 4 else { return false }
        if type == .otherMouseUp { return held.remove(number) != nil }
        if held.contains(number) { return true }
        guard type == .otherMouseDown, action != .system, invoke(action) else { return false }
        held.insert(number)
        return true
    }
}

// One immutable configuration per worker. The callback does no disk access,
// logging, enumeration, UI work or synchronous hand-off to another queue.
final class PointerWorker: @unchecked Sendable {
    private let rules: PointerRules
    private let report: @Sendable (PointerState) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var loop: CFRunLoop?
    private var tap: CFMachPort?
    private let done = DispatchGroup()
    // Event thread only.
    private let reports = DeviceReports()
    private var motion = PointerMotion()
    private var buttons = ButtonSequence()

    init(rules: PointerRules, report: @escaping @Sendable (PointerState) -> Void) {
        self.rules = rules
        self.report = report
    }

    func start() {
        done.enter()
        let worker = Thread { [self] in
            defer { done.leave() }
            autoreleasepool { run() }
        }
        worker.name = "Thermo pointer"
        worker.qualityOfService = .userInteractive
        worker.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        let port = tap, current = loop
        lock.unlock()
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        if let current { CFRunLoopStop(current) }
    }

    func wait() async {
        await withCheckedContinuation { c in done.notify(queue: .main) { c.resume() } }
    }

    private func run() {
        guard rules.mask != 0 else { report(.idle); return }
        guard !lock.withLock({ stopped }) else { return }
        defer { reports.close() }
        guard reports.open() else { report(.unavailable); return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: rules.mask, callback: { proxy, type, event, context in
                guard let context else { return .passUnretained(event) }
                let worker = Unmanaged<PointerWorker>.fromOpaque(context).takeUnretainedValue()
                return worker.filter(proxy, type, event) ? nil : .passUnretained(event)
            }, userInfo: context) else { report(.unavailable); return }
        defer { CFMachPortInvalidate(port) }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { report(.unavailable); return }
        let current = CFRunLoopGetCurrent()!
        CFRunLoopAddSource(current, source, .defaultMode)
        defer { CFRunLoopRemoveSource(current, source, .defaultMode) }
        lock.lock()
        if stopped { lock.unlock(); return }
        tap = port
        loop = current
        lock.unlock()
        report(.active)
        while !lock.withLock({ stopped }) {
            let result = CFRunLoopRunInMode(.defaultMode, 1, false)
            if result == .stopped || result == .finished { break }
        }
        lock.withLock { loop = nil; tap = nil }
    }

    private func filter(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            report(.interrupted)
            stop()
            return false
        }
        guard lock.try() else { return false }
        let cancelled = stopped
        lock.unlock()
        guard !cancelled, event.getIntegerValueField(.eventSourceUnixProcessID) == 0 else { return false }
        if type == .scrollWheel {
            if rules.reverses(trackpad: reports.trackpad(event)) {
                Wheel.reverse(event)
            }
            return false
        }
        if type == .otherMouseDown || type == .otherMouseUp || type == .otherMouseDragged {
            let number = event.getIntegerValueField(.mouseEventButtonNumber)
            let profile = reports.sideButton(at: event.timestamp).flatMap { rules.profiles[$0] }
            if buttons.handle(type, number: number, action: profile?.action(number) ?? .system, invoke: { action in
                guard event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty,
                      let (key, flags) = action.shortcut,
                      let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else { return false }
                down.flags = flags
                up.flags = flags
                down.tapPostEvent(proxy)
                up.tapPostEvent(proxy)
                return true
            }) { return true }
            if type != .otherMouseDragged { return false }
        }
        guard PointerMotion.recent(event.timestamp, now: DispatchTime.now().uptimeNanoseconds),
              let id = reports.movement(at: event.timestamp), let profile = rules.profiles[id],
              profile.changesMotion else { motion = PointerMotion(); return false }
        let system = CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY))
        let raw = CGVector(dx: event.getDoubleValueField(.eventUnacceleratedPointerMovementX),
                           dy: event.getDoubleValueField(.eventUnacceleratedPointerMovementY))
        guard let delta = motion.adjusted(id: id, profile: profile, system: system, raw: raw), delta != system else { return false }
        let location = CGPoint(x: event.location.x + delta.dx - system.dx, y: event.location.y + delta.dy - system.dy)
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(location, 0, nil, &count) == .success, count > 0,
              CGWarpMouseCursorPosition(location) == .success else { return false }
        event.location = location
        event.setDoubleValueField(.mouseEventDeltaX, value: delta.dx)
        event.setDoubleValueField(.mouseEventDeltaY, value: delta.dy)
        return false
    }
}
