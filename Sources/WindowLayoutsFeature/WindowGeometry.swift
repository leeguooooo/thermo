import CoreGraphics
import Foundation

// The layout, display choice and display transfer rules are adapted from Rectangle
// (https://github.com/rxhanson/Rectangle), MIT License, Copyright (c) 2019-2026 Ryan Hanson,
// based on Spectacle, Copyright (c) 2017 Eric Czarny. See THIRD_PARTY_LICENSES.
//
// Everything here is pure and works in the Accessibility coordinate space: the origin is the
// top-left corner of the primary display and y grows downwards.

enum WindowLayout: String, CaseIterable, Codable, Identifiable, Sendable {
    case leftHalf, rightHalf, topHalf, bottomHalf
    case topLeft, topRight, bottomLeft, bottomRight
    case leftThird, centerThird, rightThird, leftTwoThirds, rightTwoThirds
    case maximize, almostMaximize, center, restore
    case nextDisplay, previousDisplay
    var id: Self { self }

    /// English string-table key.
    var title: String {
        switch self {
        case .leftHalf: return "Left half"
        case .rightHalf: return "Right half"
        case .topHalf: return "Top half"
        case .bottomHalf: return "Bottom half"
        case .topLeft: return "Top left quarter"
        case .topRight: return "Top right quarter"
        case .bottomLeft: return "Bottom left quarter"
        case .bottomRight: return "Bottom right quarter"
        case .leftThird: return "Left third"
        case .centerThird: return "Middle third"
        case .rightThird: return "Right third"
        case .leftTwoThirds: return "Left two thirds"
        case .rightTwoThirds: return "Right two thirds"
        case .maximize: return "Fill the screen"
        case .almostMaximize: return "Almost fill the screen"
        case .center: return "Center window"
        case .restore: return "Restore previous frame"
        case .nextDisplay: return "Next display"
        case .previousDisplay: return "Previous display"
        }
    }
    /// A repeated press steps through `WindowGeometry.cycle`.
    var cycles: Bool { WindowLayoutGroup.halves.layouts.contains(self) }
    /// The frame follows from the display alone, so it can be rebuilt on another display.
    var fitsDisplay: Bool {
        switch self {
        case .center, .restore, .nextDisplay, .previousDisplay: return false
        default: return true
        }
    }
}

enum WindowLayoutGroup: String, CaseIterable, Identifiable {
    case halves, quarters, thirds, whole, displays
    var id: Self { self }
    var title: String {
        switch self {
        case .halves: return "Halves"
        case .quarters: return "Quarters"
        case .thirds: return "Thirds"
        case .whole: return "Whole window"
        case .displays: return "Between displays"
        }
    }
    var layouts: [WindowLayout] {
        switch self {
        case .halves: return [.leftHalf, .rightHalf, .topHalf, .bottomHalf]
        case .quarters: return [.topLeft, .topRight, .bottomLeft, .bottomRight]
        case .thirds: return [.leftThird, .centerThird, .rightThird, .leftTwoThirds, .rightTwoThirds]
        case .whole: return [.maximize, .almostMaximize, .center, .restore]
        case .displays: return [.nextDisplay, .previousDisplay]
        }
    }
}

/// One display: its whole frame and the part left by the menu bar and the Dock.
struct DisplayArea: Equatable, Sendable {
    let id: UInt32
    let frame: CGRect
    let visible: CGRect
    init(id: UInt32, frame: CGRect, visible: CGRect) { self.id = id; self.frame = frame; self.visible = visible }
    /// From AppKit's frames, whose origin is the bottom-left corner of the primary display.
    init(id: UInt32, appKitFrame: CGRect, appKitVisible: CGRect, primaryHeight: CGFloat) {
        self.init(id: id, frame: WindowGeometry.flipped(appKitFrame, primaryHeight: primaryHeight),
                  visible: WindowGeometry.flipped(appKitVisible, primaryHeight: primaryHeight))
    }
}

/// The displays in reading order: rows from the top, each row from the left.
struct DisplayArrangement: Equatable, Sendable {
    let displays: [DisplayArea]

    init(_ displays: [DisplayArea]) {
        // Rows of vertically overlapping displays, instead of one comparator that mixes both axes:
        // that is not a consistent order for staircase arrangements.
        let byTop = displays.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
        var rows: [[DisplayArea]] = []
        var rowBottom = -CGFloat.greatestFiniteMagnitude
        for display in byTop {
            if !rows.isEmpty, display.frame.minY < rowBottom {
                rows[rows.count - 1].append(display)
                rowBottom = max(rowBottom, display.frame.maxY)
            } else {
                rows.append([display]); rowBottom = display.frame.maxY
            }
        }
        self.displays = rows.flatMap { $0.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) } }
    }

    /// The display showing most of the window's title bar, then most of the window. A window that is
    /// off every display belongs to the nearest one.
    func display(for window: CGRect) -> DisplayArea? {
        guard WindowGeometry.usable(window) else { return displays.first }
        let titleBar = CGRect(x: window.minX, y: window.minY, width: window.width, height: 1)
        var best: (display: DisplayArea, title: CGFloat, area: CGFloat)?
        for display in displays {
            let title = WindowGeometry.area(titleBar.intersection(display.frame))
            let area = WindowGeometry.area(window.intersection(display.frame))
            guard area > 0 else { continue }
            if best == nil || (title, area) > (best!.title, best!.area) { best = (display, title, area) }
        }
        return best?.display ?? displays.min { distance(window, $0.frame) < distance(window, $1.frame) }
    }

    func neighbor(of display: DisplayArea, forward: Bool) -> DisplayArea? {
        guard displays.count > 1, let index = displays.firstIndex(where: { $0.id == display.id }) else { return nil }
        return displays[(index + (forward ? 1 : displays.count - 1)) % displays.count]
    }

    private func distance(_ window: CGRect, _ frame: CGRect) -> CGFloat {
        let dx = max(frame.minX - window.midX, 0, window.midX - frame.maxX)
        let dy = max(frame.minY - window.midY, 0, window.midY - frame.maxY)
        return dx * dx + dy * dy
    }
}

/// Where Thermo last put a window, and which step of a cycle that was.
struct WindowPlacement: Equatable, Sendable {
    var layout: WindowLayout
    var step: Int
    var frame: CGRect
    var display: UInt32
}

struct WindowPlan: Equatable, Sendable {
    var layout: WindowLayout
    var step: Int
    var frame: CGRect
    var display: DisplayArea
}

enum WindowGeometry {
    /// Repeating a half goes through these widths (or heights).
    static let cycle: [CGFloat] = [1.0 / 2, 2.0 / 3, 1.0 / 3]
    /// How far a frame may be from the expected one and still count as the same: apps round.
    static let tolerance: CGFloat = 2

    static func flipped(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }
    static func usable(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite && [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) && rect.width > 0 && rect.height > 0
    }
    static func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
    static func near(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = tolerance) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance && sameSize(a.size, b.size, tolerance: tolerance)
    }
    static func sameSize(_ a: CGSize, _ b: CGSize, tolerance: CGFloat = tolerance) -> Bool {
        abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    /// Nil when there is no display to move to.
    static func plan(_ layout: WindowLayout, window: CGRect, displays: DisplayArrangement, last: WindowPlacement?) -> WindowPlan? {
        guard let display = displays.display(for: window) else { return nil }
        switch layout {
        case .restore: return nil
        case .nextDisplay, .previousDisplay:
            guard let next = displays.neighbor(of: display, forward: layout == .nextDisplay) else { return nil }
            // A window Thermo laid out keeps its layout; any other keeps its size and relative place.
            if let last, last.layout.fitsDisplay, let frame = frame(last.layout, step: last.step, in: next.visible) {
                return .init(layout: last.layout, step: last.step, frame: frame, display: next)
            }
            return .init(layout: layout, step: 0, frame: transferred(window, from: display.visible, to: next.visible), display: next)
        case .center:
            return .init(layout: layout, step: 0, frame: centered(window.size, in: display.visible), display: display)
        default:
            let repeated = layout.cycles && last?.layout == layout && last?.display == display.id
            let step = repeated ? ((last?.step ?? 0) + 1) % cycle.count : 0
            return frame(layout, step: step, in: display.visible).map { .init(layout: layout, step: step, frame: $0, display: display) }
        }
    }

    /// The frame of a layout that depends on the display alone. Shared edges are rounded once, so
    /// neighbouring layouts meet without a gap or an overlap.
    static func frame(_ layout: WindowLayout, step: Int = 0, in area: CGRect) -> CGRect? {
        let half = cycle[step % cycle.count], third: CGFloat = 1.0 / 3
        func part(_ x0: CGFloat, _ x1: CGFloat, _ y0: CGFloat, _ y1: CGFloat) -> CGRect {
            let left = area.minX + (area.width * x0).rounded(), right = area.minX + (area.width * x1).rounded()
            let top = area.minY + (area.height * y0).rounded(), bottom = area.minY + (area.height * y1).rounded()
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        switch layout {
        case .leftHalf: return part(0, half, 0, 1)
        case .rightHalf: return part(1 - half, 1, 0, 1)
        case .topHalf: return part(0, 1, 0, half)
        case .bottomHalf: return part(0, 1, 1 - half, 1)
        case .topLeft: return part(0, 0.5, 0, 0.5)
        case .topRight: return part(0.5, 1, 0, 0.5)
        case .bottomLeft: return part(0, 0.5, 0.5, 1)
        case .bottomRight: return part(0.5, 1, 0.5, 1)
        case .leftThird: return part(0, third, 0, 1)
        case .centerThird: return part(third, 1 - third, 0, 1)
        case .rightThird: return part(1 - third, 1, 0, 1)
        case .leftTwoThirds: return part(0, 1 - third, 0, 1)
        case .rightTwoThirds: return part(third, 1, 0, 1)
        case .maximize: return area
        case .almostMaximize:
            return centered(CGSize(width: (area.width * 0.9).rounded(), height: (area.height * 0.9).rounded()), in: area)
        case .center, .restore, .nextDisplay, .previousDisplay: return nil
        }
    }

    /// Keeps the size unless the window is larger than the area.
    static func centered(_ size: CGSize, in area: CGRect) -> CGRect {
        let width = min(size.width, area.width), height = min(size.height, area.height)
        return CGRect(x: area.minX + ((area.width - width) / 2).rounded(), y: area.minY + ((area.height - height) / 2).rounded(),
                      width: width, height: height)
    }

    /// Moves a window to another display, each axis on its own: an edge that was against the display's
    /// edge stays against it, both edges follow the new display, and otherwise the window keeps its
    /// size and the relative place of its centre. Never larger than the destination.
    static func transferred(_ window: CGRect, from source: CGRect, to destination: CGRect) -> CGRect {
        guard usable(window), usable(source), usable(destination) else { return window }
        let x = transferred(origin: window.minX, length: window.width, from: (source.minX, source.width), to: (destination.minX, destination.width))
        let y = transferred(origin: window.minY, length: window.height, from: (source.minY, source.height), to: (destination.minY, destination.height))
        return CGRect(x: x.origin, y: y.origin, width: x.length, height: y.length)
    }
    private typealias Span = (origin: CGFloat, length: CGFloat)
    private static func transferred(origin: CGFloat, length: CGFloat, from source: Span, to destination: Span) -> Span {
        let edge: CGFloat = 4
        let atStart = origin - source.origin <= edge
        let atEnd = source.origin + source.length - (origin + length) <= edge
        if atStart, atEnd { return destination }
        let kept = min(length, destination.length), slack = destination.length - kept
        if atStart { return (destination.origin, kept) }
        if atEnd { return (destination.origin + slack, kept) }
        let middle = (origin + length / 2 - source.origin) / source.length
        let offset = (middle * destination.length - kept / 2).rounded()
        return (destination.origin + min(max(offset, 0), slack), kept)
    }

    /// Where to put a window that took another size than asked for (a minimum or fixed size, or a
    /// terminal's character grid): against the same edges as the target, and inside the visible area.
    static func settledOrigin(target: CGRect, actual: CGSize, in area: CGRect) -> CGPoint {
        CGPoint(x: settled(target.minX, target.width, actual: actual.width, area: (area.minX, area.width)),
                y: settled(target.minY, target.height, actual: actual.height, area: (area.minY, area.height)))
    }
    private static func settled(_ origin: CGFloat, _ length: CGFloat, actual: CGFloat, area: Span) -> CGFloat {
        if abs(actual - length) <= 1 { return origin }
        // Too large for the display: the top-left corner, with the title bar, stays reachable.
        guard actual < area.length else { return area.origin }
        let atStart = abs(origin - area.origin) <= 1
        let atEnd = abs(origin + length - area.origin - area.length) <= 1
        let wanted: CGFloat
        if atStart, atEnd { wanted = length - actual < 40 ? origin : origin + ((length - actual) / 2).rounded() }
        else if atEnd { wanted = origin + length - actual }
        else if atStart { wanted = origin }
        else { wanted = origin + ((length - actual) / 2).rounded() }
        return min(max(wanted, area.origin), area.origin + area.length - actual)
    }

    /// A saved frame, unless the display it was on is gone and its title bar could not be reached.
    static func reachable(_ frame: CGRect, displays: DisplayArrangement) -> CGRect {
        let title = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: 24)
        let shown = displays.displays.contains { let part = title.intersection($0.visible); return !part.isNull && part.width >= 60 && part.height >= 12 }
        guard !shown, let area = displays.display(for: frame)?.visible else { return frame }
        let width = min(frame.width, area.width), height = min(frame.height, area.height)
        return CGRect(x: min(max(frame.minX, area.minX), area.maxX - width), y: min(max(frame.minY, area.minY), area.maxY - height),
                      width: width, height: height)
    }
}
