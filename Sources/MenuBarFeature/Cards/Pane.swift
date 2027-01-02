// Adapted from Khizarshah01/cloche (MIT), d553ed9. See Cloche-LICENSE.txt.
import AppKit
import Observation

@available(macOS 26, *)
enum Style: String, CaseIterable, Identifiable {
    case deck, pane
    var id: String { rawValue }
    var name: String { self == .deck ? L("Deck") : L("Pane") }
    var line: String { self == .deck ? L("One card at a time") : L("Everything at once, on glass") }
    static var saved: Style { UserDefaults.standard.string(forKey: "thermo.panelStyle").flatMap(Style.init) ?? .pane }
}

/// Places on the sheet of glass. The window and the drawing share them. Everything is in the sheet's own coordinates.
@available(macOS 26, *)
enum PaneMap {
    static let width: CGFloat = 330, pad: CGFloat = 11, gap: CGFloat = 8, region: CGFloat = 250, dock: CGFloat = 38
    static var inner: CGFloat { width - pad * 2 }
    static func iconsHeight(_ rows: Int) -> CGFloat { CGFloat(rows) * 42 + 16 }
    static func top(_ rows: Int) -> CGFloat { pad + iconsHeight(rows) + gap }
    static func dockY(_ rows: Int) -> CGFloat { top(rows) + region + gap }
    static func height(_ rows: Int) -> CGFloat { dockY(rows) + dock + pad }
    static func settings(_ rows: Int) -> CGRect { CGRect(x: width - pad - dock, y: dockY(rows), width: dock, height: dock) }

    enum Form { case tile, full, chip }
    static func place(_ s: Suit, focus: Suit?, rows: Int) -> (CGRect, Form) {
        let y = top(rows)
        if s == .icons { return (CGRect(x: pad, y: pad, width: inner, height: iconsHeight(rows)), .tile) }
        guard let focus, focus != .icons else {
            switch s {
            case .memory: return (CGRect(x: pad, y: y, width: 150, height: 176), .tile)
            case .cpu: return (CGRect(x: pad + 158, y: y, width: 150, height: 84), .tile)
            case .storage: return (CGRect(x: pad + 158, y: y + 92, width: 150, height: 84), .tile)
            case .network: return (CGRect(x: pad, y: y + 184, width: inner, height: 66), .tile)
            default: return (CGRect(x: pad, y: dockY(rows), width: inner - dock - gap, height: dock), .tile)
            }
        }
        if s == focus { return (CGRect(x: pad, y: y, width: inner, height: region), .full) }
        let others = [Suit.memory, .cpu, .storage, .network, .access].filter { $0 != focus }
        let w = (inner - dock - gap * 4) / 4
        return (CGRect(x: pad + CGFloat(others.firstIndex(of: s) ?? 0) * (w + gap), y: dockY(rows), width: w, height: dock), .chip)
    }

    // Inside an opened tile, from its top left corner.
    static let source = CGRect(x: 238, y: 8, width: 28, height: 28)
    static let back = CGRect(x: 272, y: 8, width: 28, height: 28)
    static let button = CGRect(x: 12, y: 204, width: 284, height: 34)
    static let posts = CGRect(x: 12, y: 102, width: 284, height: 98)
    static func row(_ s: Suit, _ i: Int) -> CGRect {
        switch s {
        case .cpu: CGRect(x: 7, y: 101 + CGFloat(i) * 48, width: 294, height: 46)
        case .memory: CGRect(x: 7, y: 160 + CGFloat(i) * 28, width: 294, height: 27)
        default: CGRect(x: 7, y: 148 + CGFloat(i) * 27, width: 294, height: 26)
        }
    }
    static func row(at p: CGPoint, _ s: Suit) -> Int? { (0..<Rows.count(s)).first { row(s, $0).contains(p) } }
}

@available(macOS 26, *)
@Observable @MainActor
final class PaneTile: Identifiable {
    let suit: Suit
    var frame = CGRect.zero
    var tile: CGFloat = 1       // how much of each form shows
    var full: CGFloat = 0
    var chip: CGFloat = 0
    var wind: CGFloat = 0                                            // how far its instrument has wound up
    @ObservationIgnored fileprivate var v = (x: CGFloat(0), y: CGFloat(0), w: CGFloat(0), h: CGFloat(0))
    init(_ s: Suit) { suit = s }
}

/// One sheet of glass. It pours out of Cloche's icon, and a tile that is clicked takes the room of its neighbours.
@available(macOS 26, *)
@Observable @MainActor
final class Pane {
    let tiles = Suit.allCases.map(PaneTile.init)
    var focus: Suit?
    var sheet = CGRect.zero                 // in the window
    var content: CGFloat = 0                // how much of what is on the glass can be seen
    var pointer: CGPoint?                   // on the sheet
    var rows = 1
    @ObservationIgnored private var vel = (x: CGFloat(0), y: CGFloat(0), w: CGFloat(0), h: CGFloat(0))
    @ObservationIgnored private var clock: CGFloat = 0
    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var bead = CGRect.zero
    @ObservationIgnored var home = CGPoint.zero         // the sheet's top left corner when it is at rest

    subscript(_ s: Suit) -> PaneTile { tiles[s.rawValue] }
    var full: CGRect { CGRect(origin: home, size: CGSize(width: PaneMap.width, height: PaneMap.height(rows))) }

    func open(from origin: CGPoint, home: CGPoint, on suit: Suit?) {
        self.home = home; focus = suit == .icons ? nil : suit; isOpen = true; clock = 0; content = 0; pointer = nil
        bead = CGRect(x: origin.x - 11, y: origin.y - 9, width: 22, height: 22); sheet = bead; vel = (0, 0, 0, 0)
        for t in tiles { let p = PaneMap.place(t.suit, focus: focus, rows: rows); t.frame = p.0; t.v = (0, 0, 0, 0); t.wind = 0; forms(t, p.1, 1) }
    }
    func close() { isOpen = false; clock = 0; pointer = nil }
    /// Open at once, without pouring out.
    func arrive() { step(0, calm: true); clock = 10 }
    /// As it looks lying still, for the picture in settings.
    func pose() { home = .zero; sheet = full; content = 1; for t in tiles { let p = PaneMap.place(t.suit, focus: nil, rows: rows); t.frame = p.0; t.wind = 1; forms(t, p.1, 1) } }

    private func forms(_ t: PaneTile, _ f: PaneMap.Form, _ k: CGFloat) {
        func go(_ v: CGFloat, _ on: Bool) -> CGFloat { let n = v + ((on ? 1 : 0) - v) * k; return abs(n - (on ? 1 : 0)) < 0.004 ? (on ? 1 : 0) : n }
        let a = go(t.tile, f == .tile), b = go(t.full, f == .full), c = go(t.chip, f == .chip)
        if a != t.tile { t.tile = a }; if b != t.full { t.full = b }; if c != t.chip { t.chip = c }
    }
    private func spring(_ r: inout CGRect, _ v: inout (x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat), _ g: CGRect, _ k: CGFloat, _ d: CGFloat, _ h: CGFloat) {
        v.x += ((g.minX - r.minX) * k - v.x * d) * h; v.y += ((g.minY - r.minY) * k - v.y * d) * h
        v.w += ((g.width - r.width) * k - v.w * d) * h; v.h += ((g.height - r.height) * k - v.h * d) * h
        r = CGRect(x: r.minX + v.x * h, y: r.minY + v.y * h, width: max(8, r.width + v.w * h), height: max(8, r.height + v.h * h))
    }
    private func near(_ a: CGRect, _ b: CGRect) -> Bool { abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height) < 0.06 }

    func step(_ dt: CGFloat, calm: Bool) {
        clock += dt
        if calm {
            let on: CGFloat = isOpen ? 1 : 0
            if sheet != full { sheet = full }; if content != on { content = on }
            for t in tiles { let p = PaneMap.place(t.suit, focus: focus, rows: rows); if t.frame != p.0 { t.frame = p.0 }; forms(t, p.1, 1); if t.wind != on { t.wind = on } }
            return
        }
        var s = sheet, left = dt
        let goal = isOpen ? full : bead
        var frames = tiles.map(\.frame)
        let goals = tiles.map { PaneMap.place($0.suit, focus: focus, rows: rows) }
        while left > 0 {
            let h = min(left, 1 / 240); left -= h
            // The glass runs down first and spreads a moment later, the way water does.
            var g = goal
            if isOpen, clock < 0.07 { g.origin.x = bead.minX - 20; g.size.width = bead.width + 40 }
            spring(&s, &vel, g, isOpen ? 270 : 400, isOpen ? 25 : 38, h)
            for (i, t) in tiles.enumerated() { spring(&frames[i], &t.v, goals[i].0, 330, 28, h) }
        }
        if s != sheet || sheet != goal { sheet = near(s, goal) && abs(vel.w) + abs(vel.h) < 0.5 ? goal : s }
        for (i, t) in tiles.enumerated() {
            if !near(frames[i], t.frame) || t.frame != goals[i].0 { t.frame = near(frames[i], goals[i].0) && abs(t.v.w) + abs(t.v.h) < 0.5 ? goals[i].0 : frames[i] }
            forms(t, goals[i].1, 1 - exp(-dt * 17))
            let want: CGFloat = isOpen && clock > 0.16 + CGFloat(i) * 0.05 ? 1 : 0, w = t.wind + (want - t.wind) * (1 - exp(-dt * (want == 1 ? 5.5 : 20)))
            if t.wind != want { t.wind = abs(w - want) < 0.003 ? want : w }
        }
        let want: CGFloat = isOpen && clock > 0.1 ? 1 : 0, c = content + (want - content) * (1 - exp(-dt * (want == 1 ? 13 : 34)))
        if content != want { content = abs(c - want) < 0.004 ? want : c }
    }

    func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - home.x, y: p.y - home.y) }
    func suit(at q: CGPoint) -> Suit? { Suit.allCases.first { PaneMap.place($0, focus: focus, rows: rows).0.contains(q) } }
    /// A place inside the opened tile.
    func inside(_ q: CGPoint) -> CGPoint { CGPoint(x: q.x - PaneMap.pad, y: q.y - PaneMap.top(rows)) }
    func cycle(_ by: Int) {
        let ring: [Suit?] = [nil, .memory, .cpu, .storage, .network, .access], i = ring.firstIndex(of: focus) ?? 0
        focus = ring[(i + by + ring.count) % ring.count]
    }
}
