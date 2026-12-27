import CoreGraphics

enum SideAction: String, CaseIterable, Codable, Sendable {
    case system, back, forward, missionControl

    var shortcut: (CGKeyCode, CGEventFlags)? {
        switch self {
        case .system: nil
        case .back: (33, .maskCommand)
        case .forward: (30, .maskCommand)
        case .missionControl: (126, .maskControl)
        }
    }
}

struct PointerProfile: Codable, Equatable, Sendable {
    var speed = 1.0
    var linear = false
    var fourth: SideAction = .system
    var fifth: SideAction = .system

    var changesMotion: Bool { speed != 1 || linear }
    func action(_ number: Int64) -> SideAction {
        switch number {
        case 3: fourth
        case 4: fifth
        default: .system
        }
    }
}

struct PointerRules: Codable, Equatable, Sendable {
    var reverseMouse = false
    var reverseTrackpad = false
    var profiles: [String: PointerProfile] = [:]

    func reverses(trackpad: Bool?) -> Bool {
        guard let trackpad else { return false }
        return trackpad ? reverseTrackpad : reverseMouse
    }
    var changesMotion: Bool { profiles.values.contains { $0.changesMotion } }
    var mask: CGEventMask {
        var types: [CGEventType] = []
        if reverseMouse || reverseTrackpad { types.append(.scrollWheel) }
        if changesMotion {
            types += [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        }
        if profiles.values.contains(where: { $0.fourth != .system || $0.fifth != .system }) {
            types += [.otherMouseDown, .otherMouseUp, .otherMouseDragged]
        }
        return types.reduce(0) { $0 | (1 << $1.rawValue) }
    }
}

struct PointerDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let trackpad: Bool
}

// A mouse report and the corresponding Quartz event may arrive on different
// schedules. Discard stale, ambiguous or synthetic motion instead of guessing.
struct ReportWindow {
    private var current: (id: String, time: UInt64)?
    private var other: UInt64?
    private let ttl: UInt64 = 25_000_000
    mutating func record(_ id: String, at time: UInt64) {
        guard time >= current?.time ?? 0 else { return }
        if current?.id != id { other = current?.time }
        current = (id, time)
    }
    func competing(at time: UInt64) -> Bool {
        guard let other else { return false }
        return time < other || time - other <= ttl
    }
    func device(at time: UInt64) -> String? {
        guard let current, time >= current.time, time - current.time <= ttl else { return nil }
        if competing(at: time) { return nil }
        return current.id
    }
}

struct PointerMotion {
    static func recent(_ stamp: UInt64, now: UInt64) -> Bool {
        stamp <= now && now - stamp <= 50_000_000
    }
    private var remainder = CGVector.zero
    private var last: String?
    mutating func adjusted(id: String, profile: PointerProfile, system: CGVector, raw: CGVector) -> CGVector? {
        if last != id { remainder = .zero; last = id }
        guard profile.changesMotion, (0.25...3).contains(profile.speed),
              system != .zero, !profile.linear || raw != .zero else { remainder = .zero; return nil }
        let input = profile.linear ? raw : system
        let x = input.dx * profile.speed + remainder.dx
        let y = input.dy * profile.speed + remainder.dy
        guard abs(x - system.dx) <= 96, abs(y - system.dy) <= 96 else { remainder = .zero; return nil }
        let result = CGVector(dx: x.rounded(), dy: y.rounded())
        remainder = CGVector(dx: x - result.dx, dy: y - result.dy)
        return result
    }
}

enum Wheel {
    static func trackpad(known: Bool?, continuous: Bool, phased: Bool, competing: Bool) -> Bool? {
        guard !competing else { return nil }
        if let known { return known }
        if !continuous { return false }
        return phased ? true : nil
    }
    static func reverse(_ event: CGEvent) {
        // Quartz recalculates the point and fixed deltas when a line delta changes.
        // Capture every axis before the first write.
        func pair(_ a: CGEventField, _ b: CGEventField) -> (Double, Double) {
            (event.getDoubleValueField(a), event.getDoubleValueField(b))
        }
        let lines = pair(.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2)
        let points = pair(.scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2)
        let fixed = pair(.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2)
        let accelerated = pair(.scrollWheelEventAcceleratedDeltaAxis1, .scrollWheelEventAcceleratedDeltaAxis2)
        let raw = pair(.scrollWheelEventRawDeltaAxis1, .scrollWheelEventRawDeltaAxis2)
        func invert(_ values: (Double, Double), _ a: CGEventField, _ b: CGEventField) {
            event.setDoubleValueField(a, value: -values.0)
            event.setDoubleValueField(b, value: -values.1)
        }
        invert(lines, .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2)
        invert(points, .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2)
        invert(fixed, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2)
        invert(accelerated, .scrollWheelEventAcceleratedDeltaAxis1, .scrollWheelEventAcceleratedDeltaAxis2)
        invert(raw, .scrollWheelEventRawDeltaAxis1, .scrollWheelEventRawDeltaAxis2)
    }
}
