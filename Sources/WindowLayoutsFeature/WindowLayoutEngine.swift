import CoreGraphics
import Foundation
import ThermoL10n

/// Why a window was left alone, or only partly changed.
enum WindowRefusal: Error, Equatable, Sendable {
    case noPermission, noWindow, notResponding, fullScreen, unsupported, oneDisplay, nothingToRestore, unmoved
    var text: String {
        switch self {
        case .noPermission: return tr("Allow Accessibility access before arranging windows.")
        case .noWindow: return tr("The front app has no window to arrange.")
        case .notResponding: return tr("The front app did not answer. Try again in a moment.")
        case .fullScreen: return tr("A full-screen window cannot be arranged. Leave full screen first.")
        case .unsupported: return tr("This kind of window cannot be arranged.")
        case .oneDisplay: return tr("Only one display is connected.")
        case .nothingToRestore: return tr("Thermo has no earlier frame for this window.")
        case .unmoved: return tr("The app did not let its window be moved.")
        }
    }
}

enum WindowOutcome: Equatable, Sendable {
    case placed(CGRect)
    /// Moved, but the window kept a size of its own.
    case otherSize(CGRect)
    case refused(WindowRefusal)
}

/// The window being arranged. Calls may block on the other app, so they never run on the main thread.
protocol ArrangeableWindow {
    /// Stays the same for one window across lookups.
    var identity: AnyHashable { get }
    var canResize: Bool { get }
    /// Throws when this window cannot be arranged at all.
    func check() throws
    func frame() -> CGRect?
    func setPosition(_ value: CGPoint)
    func setSize(_ value: CGSize)
    /// Wraps a group of changes in whatever the app needs to apply them at once.
    func adjusting(_ changes: () -> Void)
}

/// The last placement and the frame to go back to, per window. Held in memory only.
struct WindowHistory {
    private struct Entry { var last: WindowPlacement?; var original: CGRect }
    private var entries: [AnyHashable: Entry] = [:]
    private var order: [AnyHashable] = []
    let limit: Int
    init(limit: Int = 64) { self.limit = limit }
    var count: Int { entries.count }

    /// Nil once the person has moved or resized the window themselves.
    func placement(_ window: AnyHashable, current: CGRect) -> WindowPlacement? {
        entries[window]?.last.flatMap { WindowGeometry.near($0.frame, current) ? $0 : nil }
    }
    func original(_ window: AnyHashable) -> CGRect? { entries[window]?.original }
    mutating func record(_ placement: WindowPlacement, for window: AnyHashable, before: CGRect) {
        let original = self.placement(window, current: before) == nil ? before : entries[window]?.original ?? before
        entries[window] = Entry(last: placement, original: original)
        order.removeAll { $0 == window }; order.append(window)
        while order.count > limit { entries[order.removeFirst()] = nil }
    }
    mutating func forget(_ window: AnyHashable) { entries[window] = nil; order.removeAll { $0 == window } }
}

/// Runs one arrangement at a time on its own queue. Between requests it holds no timer or observer.
final class WindowLayoutEngine: @unchecked Sendable {
    typealias Lookup = @Sendable (WindowTarget) throws -> any ArrangeableWindow
    private let queue = DispatchQueue(label: "dev.thermo.window-layouts", qos: .userInteractive)
    private let lookup: Lookup
    private let pause: @Sendable () -> Void
    private var history = WindowHistory()

    init(lookup: @escaping Lookup = { try AXArrangeableWindow.front(of: $0) },
         pause: @escaping @Sendable () -> Void = { Thread.sleep(forTimeInterval: 0.025) }) {
        self.lookup = lookup; self.pause = pause
    }

    func arrange(_ layout: WindowLayout, target: WindowTarget, displays: DisplayArrangement) async -> WindowOutcome {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.perform(layout, target: target, displays: displays)) }
        }
    }
    /// Returns after any running request; saved frames are dropped.
    func finish() async {
        await withCheckedContinuation { done in queue.async { self.history = WindowHistory(); done.resume() } }
    }

    private func perform(_ layout: WindowLayout, target: WindowTarget, displays: DisplayArrangement) -> WindowOutcome {
        do {
            let window = try lookup(target)
            try window.check()
            guard let before = window.frame(), WindowGeometry.usable(before) else { throw WindowRefusal.notResponding }
            if layout == .restore { return try restore(window, before: before, displays: displays) }
            let last = history.placement(window.identity, current: before)
            guard let plan = WindowGeometry.plan(layout, window: before, displays: displays, last: last) else {
                throw displays.displays.count < 2 && [.nextDisplay, .previousDisplay].contains(layout) ? WindowRefusal.oneDisplay : .unsupported
            }
            let crossing = displays.display(for: before)?.id != plan.display.id
            let after = try move(window, from: before, to: plan.frame, area: plan.display.visible, crossing: crossing)
            history.record(.init(layout: plan.layout, step: plan.step, frame: after, display: plan.display.id), for: window.identity, before: before)
            return WindowGeometry.sameSize(after.size, plan.frame.size) ? .placed(after) : .otherSize(after)
        } catch { return .refused(error as? WindowRefusal ?? .notResponding) }
    }

    private func restore(_ window: any ArrangeableWindow, before: CGRect, displays: DisplayArrangement) throws -> WindowOutcome {
        guard let original = history.original(window.identity) else { throw WindowRefusal.nothingToRestore }
        let target = WindowGeometry.reachable(original, displays: displays)
        let crossing = displays.display(for: before)?.id != displays.display(for: target)?.id
        let after = try move(window, from: before, to: target, area: nil, crossing: crossing)
        history.forget(window.identity)
        return WindowGeometry.sameSize(after.size, target.size) ? .placed(after) : .otherSize(after)
    }

    /// Accessibility sets size and position separately, and macOS limits a size to what fits where the
    /// window is now. So: size, position, then size again if it did not take (as Rectangle does).
    private func move(_ window: any ArrangeableWindow, from before: CGRect, to target: CGRect, area: CGRect?, crossing: Bool) throws -> CGRect {
        guard !WindowGeometry.near(before, target, tolerance: 0.5) else { return before }
        let resizes = window.canResize && !WindowGeometry.sameSize(before.size, target.size, tolerance: 0.5)
        var after = before
        func apply() {
            window.adjusting {
                if resizes { window.setSize(target.size) }
                window.setPosition(target.origin)
                if resizes, let now = window.frame(), !WindowGeometry.sameSize(now.size, target.size, tolerance: 1) { window.setSize(target.size) }
            }
        }
        apply()
        guard let first = window.frame() else { throw WindowRefusal.notResponding }
        after = first
        if crossing, resizes, !WindowGeometry.sameSize(after.size, target.size, tolerance: 1) {
            // The app may still be adopting the new display.
            pause(); apply(); after = window.frame() ?? after
        }
        if let area {
            let origin = WindowGeometry.settledOrigin(target: target, actual: after.size, in: area)
            if abs(origin.x - after.minX) > 0.5 || abs(origin.y - after.minY) > 0.5 {
                window.adjusting { window.setPosition(origin) }
                after = window.frame() ?? after
            }
        }
        // A window already in the only place it can take is not a failure.
        if WindowGeometry.near(before, after, tolerance: 0.5) {
            let expected = area.map { WindowGeometry.settledOrigin(target: target, actual: after.size, in: $0) } ?? target.origin
            if abs(expected.x - after.minX) > WindowGeometry.tolerance || abs(expected.y - after.minY) > WindowGeometry.tolerance { throw WindowRefusal.unmoved }
        }
        return after
    }
}
