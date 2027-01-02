// Adapted from Khizarshah01/cloche (MIT), d553ed9. See Cloche-LICENSE.txt.
import AppKit
import Observation

@available(macOS 26, *)
enum Suit: Int, CaseIterable, Identifiable {
    case icons, storage, memory, cpu, network, access
    var id: Int { rawValue }
    var name: String { [L("Icons"), L("Storage"), L("Memory"), L("CPU"), L("Network"), L("Access")][rawValue] }
    static let count = allCases.count
}

@available(macOS 26, *)
@Observable @MainActor
final class Card: Identifiable {
    let suit: Suit
    var pos = CGPoint.zero
    var angle: CGFloat = 0
    var scale: CGFloat = 0.06
    var tilt = CGSize.zero
    var z: Double = 0
    var reveal: CGFloat = 0             // how far the card's own instrument has wound up
    var pointer: CGPoint?               // in the card's own coordinates
    @ObservationIgnored var vel = CGVector.zero
    @ObservationIgnored var spin: CGFloat = 0
    @ObservationIgnored var grow: CGFloat = 0
    @ObservationIgnored var wind: CGFloat = 0
    /// Out to one side, on its way to the bottom or the top of the deck.
    @ObservationIgnored var away: (side: CGFloat, toBottom: Bool)?
    init(_ s: Suit) { suit = s }
}

/// Six cards on springs. They hang from the menu bar as a stack, or lie side by side as a hand.
@available(macOS 26, *)
@Observable @MainActor
final class Deck {
    static let size = CGSize(width: 288, height: 356)
    static let corner: CGFloat = 54
    static let drop: CGFloat = 24           // gap between the menu bar and the stack
    static let tabPitch: CGFloat = 44

    let cards = Suit.allCases.map(Card.init)
    let tray = Tray()
    let vitals: Vitals
    let access: Access
    let gauges = Gauges()
    let pane = Pane()
    var style = Style.saved
    @ObservationIgnored var width: CGFloat = 1160

    var order = Suit.allCases               // top card first
    var isSpread = false
    var stage: CGFloat = 200                // where the tabs sit
    var appear: CGFloat = 0
    var hoverTab: Int?
    var hint: String?
    @ObservationIgnored private(set) var isOpen = false
    @ObservationIgnored var origin = CGPoint(x: 200, y: 12)
    @ObservationIgnored var center: CGFloat = 200
    @ObservationIgnored var handCenter: CGFloat = 200
    @ObservationIgnored var top: CGFloat = 30
    @ObservationIgnored var cursor: CGPoint?
    @ObservationIgnored var grab: (offset: CGVector, grip: CGFloat)?
    @ObservationIgnored var pressed: Suit?
    @ObservationIgnored private var clock: CGFloat = 0
    @ObservationIgnored private var fan: CGFloat = 1
    @ObservationIgnored private var riffle: [(at: CGFloat, forward: Bool, side: CGFloat)] = []
    @ObservationIgnored var onFlip: (() -> Void)?

    init(vitals: Vitals, access: Access) { self.vitals = vitals; self.access = access }

    var calm: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    subscript(_ s: Suit) -> Card { cards[s.rawValue] }
    var front: Suit { order[0] }
    var rest: CGPoint { CGPoint(x: center, y: top + Self.drop + Self.size.height / 2) }
    var tabsY: CGFloat { top + Self.drop + Self.size.height + 36 }
    func tabX(_ i: Int) -> CGFloat { stage + (CGFloat(i) - CGFloat(Suit.count) / 2) * Self.tabPitch }

    func open(on suit: Suit = .icons) {
        isOpen = true; isSpread = false; clock = 0; appear = 0; stage = center; fan = 1
        order = (0..<Suit.count).map { Suit(rawValue: (suit.rawValue + $0) % Suit.count)! }
        riffle = []; grab = nil; pressed = nil; cursor = nil; hoverTab = nil
        for c in cards {
            c.pos = origin; c.vel = .zero; c.scale = 0.06; c.grow = 0; c.angle = -70; c.spin = 0
            c.reveal = 0; c.wind = 0; c.tilt = .zero; c.pointer = nil; c.away = nil
        }
        tray.pane = style == .pane
        if style == .pane {
            pane.rows = tray.paneRows
            let x = min(max(origin.x, PaneMap.width / 2 + 14), width - PaneMap.width / 2 - 14)
            pane.open(from: origin, home: CGPoint(x: x - PaneMap.width / 2, y: top + 8), on: suit)
        }
        gauges.settle(vitals); tray.open()
        if !Self.lively { arrive() }
    }
    /// The switch in settings. Off: it is simply there, and simply gone. What happens in between still moves.
    static let livelyKey = "thermo.animateOpening"
    static var lively: Bool { UserDefaults.standard.object(forKey: livelyKey) as? Bool ?? true }
    private func arrive() {
        clock = 10
        if style == .pane { pane.arrive() } else { still() }
        tray.arrive()
    }
    func close() { isOpen = false; clock = 0; riffle = []; grab = nil; pressed = nil; cursor = nil; hoverTab = nil; tray.close(); pane.close(); cards.forEach { $0.pointer = nil } }
    var gathered: Bool { !isOpen && (clock > 0.4 || calm || !Self.lively) }

    // MARK: Moves

    /// The top card goes to the bottom, or the bottom one comes to the top.
    func flip(forward: Bool = true, side: CGFloat = -1) {
        let s = forward ? order.removeFirst() : order.removeLast()
        if forward { order.append(s) } else { order.insert(s, at: 0) }
        if !calm { self[s].away = (side, forward) }
        cards.forEach { $0.pointer = nil }
        tray.hover(nil); onFlip?()
    }

    /// Riffles to a card, by whichever way round is shorter.
    func show(_ s: Suit) {
        if isSpread { isSpread = false; order = (0..<Suit.count).map { Suit(rawValue: (s.rawValue + $0) % Suit.count)! }; onFlip?(); return }
        guard let n = order.firstIndex(of: s), n > 0, riffle.isEmpty else { return }
        let forward = n <= Suit.count / 2, count = forward ? n : Suit.count - n
        for i in 0..<count { riffle.append((clock + CGFloat(i) * 0.085, forward, forward ? -1 : 1)) }
    }
    func spread(_ on: Bool) {
        guard on != isSpread else { return }
        isSpread = on; grab = nil; cards.forEach { $0.away = nil; $0.pointer = nil }; tray.hover(nil); onFlip?()
    }

    /// Let go of the top card: a flick sends it round, a pull lays the deck out, a push up puts it away.
    enum Release { case back, flipped, spread, dismiss }
    func letGo(velocity v: CGVector) -> Release {
        guard let g = grab else { return .back }
        grab = nil
        let x = g.offset.dx, y = g.offset.dy
        if abs(x) > 84 || (abs(v.dx) > 520 && abs(x) > 14) { flip(side: (abs(v.dx) > 520 ? v.dx : x) < 0 ? -1 : 1); return .flipped }
        if y > 96, y > abs(x) { spread(true); return .spread }
        if y < -64, -y > abs(x) { return .dismiss }
        return .back
    }

    // MARK: Places

    private struct Place { var p: CGPoint, a: CGFloat, s: CGFloat, z: Double }
    private func place(_ c: Card) -> Place {
        if isSpread {
            let i = CGFloat(c.suit.rawValue) - CGFloat(Suit.count - 1) / 2
            let fit = min(1, width / 1160)
            return Place(p: CGPoint(x: handCenter + i * 184 * fit, y: rest.y - 22 + i * i * 6), a: i * 2.3, s: 0.665 * fit, z: Double(c.suit.rawValue))
        }
        let n = CGFloat(order.firstIndex(of: c.suit) ?? 0)
        let lift: CGFloat = n > 0 && hoverTab == c.suit.rawValue ? 1 : 0
        return Place(p: CGPoint(x: rest.x + n * 15 * fan + lift * 26, y: rest.y + n * 4), a: n * 2.7 * fan + lift * 4, s: 1 - n * 0.028, z: Double(10 - n))
    }

    // MARK: Physics

    func step(_ dt: CGFloat) {
        clock += dt
        while let r = riffle.first, clock >= r.at { riffle.removeFirst(); flip(forward: r.forward, side: r.side) }
        gauges.step(dt, vitals)
        if style == .pane {
            if pane.rows != tray.paneRows { pane.rows = tray.paneRows }
            pane.step(min(dt, 1 / 20), calm: calm); tray.step(min(dt, 1 / 20), calm: calm); return
        }
        var left = min(dt, 1 / 20)
        if calm { still() } else { while left > 0 { let h = min(left, 1 / 240); tick(h); left -= h } }
        tray.step(min(dt, 1 / 20), calm: calm)
        aim()
    }

    /// Reduce Motion: everything is simply where it belongs.
    private func still() {
        for c in cards {
            let g = place(c)
            set(c, g.p, g.a, isOpen ? g.s : 0.06, g.z)
            c.vel = .zero; c.tilt = .zero; c.away = nil
            let r: CGFloat = isSpread || c.suit == front ? 1 : 0
            if c.reveal != r { c.reveal = r }
        }
        if stage != (isSpread ? handCenter : center) { stage = isSpread ? handCenter : center }
        if appear != (isOpen ? 1 : 0) { appear = isOpen ? 1 : 0 }
    }
    /// Only writes what changed, so a deck at rest costs nothing to draw.
    private func set(_ c: Card, _ p: CGPoint, _ a: CGFloat, _ s: CGFloat, _ z: Double) {
        if abs(c.pos.x - p.x) > 0.01 || abs(c.pos.y - p.y) > 0.01 { c.pos = p }
        if abs(c.angle - a) > 0.002 { c.angle = a }
        if abs(c.scale - s) > 0.0001 { c.scale = s }
        if c.z != z { c.z = z }
    }

    private func tick(_ h: CGFloat) {
        let near = cursor.map { !isSpread && $0.x > rest.x + 118 && $0.x < rest.x + 274 && $0.y > top && $0.y < tabsY - 24 } ?? false
        fan += ((near ? 1.75 : 1) - fan) * min(1, h * 12)
        let goalStage = isSpread ? handCenter : center
        if abs(stage - goalStage) > 0.05 { stage += (goalStage - stage) * min(1, h * 11) }
        let goalAppear: CGFloat = isOpen && clock > 0.22 ? 1 : 0
        if abs(appear - goalAppear) > 0.002 { appear += (goalAppear - appear) * min(1, h * (isOpen ? 10 : 26)) }

        for c in cards {
            var g = place(c), k: CGFloat = 250, d: CGFloat = 23
            let n = CGFloat(order.firstIndex(of: c.suit) ?? 0)
            let top = !isSpread && n == 0 && c.away == nil
            if !isOpen { g.p = origin; g.a = -30; g.s = 0.05; k = 420; d = 37 }
            else if clock < (CGFloat(Suit.count) - 1 - n) * 0.04 { g.p = origin; g.a = -70; g.s = 0.06 }     // dealt from the bottom up
            else if let away = c.away {
                g.p = CGPoint(x: rest.x + away.side * 330, y: rest.y + 16); g.a = away.side * 15; g.s = 0.97; k = 270; d = 19
                g.z = away.toBottom ? 30 : -1
                if abs(c.pos.x - rest.x) > 212 { c.away = nil; c.vel.dx *= 0.35; g = place(c) }
            } else if top, let grab {
                g.p.x += grab.offset.dx; g.p.y += grab.offset.dy
                g.a = max(-20, min(20, grab.offset.dx * 0.055 * grab.grip)); k = 1100; d = 58; g.z = 30
            } else if isSpread, let cursor, hit(cursor)?.suit == c.suit { g.s = 0.75; g.p.y -= 8; g.a *= 0.4; g.z = 20 }
            if pressed == c.suit, grab == nil, isOpen { g.s *= 0.975 }

            c.vel.dx += ((g.p.x - c.pos.x) * k - c.vel.dx * d) * h; c.vel.dy += ((g.p.y - c.pos.y) * k - c.vel.dy * d) * h
            c.spin += ((g.a - c.angle) * k * 0.8 - c.spin * d * 0.85) * h
            c.grow += ((g.s - c.scale) * 300 - c.grow * 26) * h
            // A moving card leans into its motion.
            set(c, CGPoint(x: c.pos.x + c.vel.dx * h, y: c.pos.y + c.vel.dy * h), c.angle + c.spin * h, max(0.02, c.scale + c.grow * h), g.z)

            var lean = CGSize.zero
            if isOpen, grab == nil, tray.held == nil, let p = c.pointer {
                lean = CGSize(width: (p.x / Self.size.width - 0.5) * 13, height: (0.5 - p.y / Self.size.height) * 10)
            }
            let t = CGSize(width: c.tilt.width + (lean.width - c.tilt.width) * min(1, h * 13), height: c.tilt.height + (lean.height - c.tilt.height) * min(1, h * 13))
            if abs(t.width - lean.width) + abs(t.height - lean.height) > 0.004 { c.tilt = t }

            let late = isSpread ? CGFloat(c.suit.rawValue) * 0.02 : 0
            let want: CGFloat = isOpen && (isSpread || (n == 0 && c.away == nil)) && clock > 0.26 + late ? 1 : 0
            c.wind += ((want - c.reveal) * (want == 1 ? 46 : 160) - c.wind * (want == 1 ? 13.6 : 25)) * h
            let r = min(1, max(0, c.reveal + c.wind * h))
            if abs(r - c.reveal) > 0.00001, abs(want - c.reveal) > 0.0004 { c.reveal = r } else if c.reveal != want { c.reveal = want; c.wind = 0 }
        }
    }

    // MARK: Pointer

    func local(_ p: CGPoint, _ c: Card) -> CGPoint {
        let a = -c.angle * .pi / 180, x = p.x - c.pos.x, y = p.y - c.pos.y
        return CGPoint(x: (x * cos(a) - y * sin(a)) / c.scale + Self.size.width / 2, y: (x * sin(a) + y * cos(a)) / c.scale + Self.size.height / 2)
    }
    /// The other way round: a place on a card, in the window.
    func global(_ p: CGPoint, _ c: Card) -> CGPoint {
        let a = c.angle * .pi / 180, x = (p.x - Self.size.width / 2) * c.scale, y = (p.y - Self.size.height / 2) * c.scale
        return CGPoint(x: c.pos.x + x * cos(a) - y * sin(a), y: c.pos.y + x * sin(a) + y * cos(a))
    }
    func hit(_ p: CGPoint) -> Card? {
        cards.filter { CGRect(origin: .zero, size: Self.size).contains(local(p, $0)) && $0.scale > 0.4 }.max { $0.z < $1.z }
    }
    func tab(at p: CGPoint) -> Int? {
        (0...Suit.count).first { abs(p.x - tabX($0)) <= Self.tabPitch / 2 && abs(p.y - tabsY) <= 22 }
    }
    func hover(_ p: CGPoint?) {
        cursor = p
        guard style == .pane else { return aim() }
        let q = p.map(pane.local)
        if q != pane.pointer { pane.pointer = q }
        if tray.held == nil { tray.hover(q.flatMap { PaneMap.place(.icons, focus: nil, rows: pane.rows).0.contains($0) ? $0 : nil }) }
    }

    /// The card under the pointer follows it, also when it is the card that moved.
    private func aim() {
        guard isOpen else { return }
        let t = grab == nil ? cursor.flatMap(tab(at:)) : nil
        if t != hoverTab { hoverTab = t }
        let under = grab == nil ? cursor.flatMap(hit) : nil
        for c in cards {
            let live = c === under && (isSpread || (c.suit == front && c.away == nil))
            let q = live ? cursor.map { local($0, c) } : nil
            if let q, let was = c.pointer, abs(q.x - was.x) + abs(q.y - was.y) < 0.3 { continue }
            if q != c.pointer { c.pointer = q }
        }
        if tray.held == nil, !tray.byKeys || cursor != nil { tray.hover(isSpread ? nil : self[.icons].pointer) }
    }
}

/// Needles between two readings, so nothing on a card jumps.
@available(macOS 26, *)
@Observable @MainActor
final class Gauges {
    var cores: [CGFloat] = []
    var slide: CGFloat = 0          // 1 = a new line has just arrived at the right edge
    @ObservationIgnored private var beats = 0

    func settle(_ v: Vitals) { cores = v.cores.map { CGFloat($0) }; beats = v.beats; slide = 0 }

    func step(_ dt: CGFloat, _ v: Vitals) {
        if cores.count != v.cores.count { settle(v) }
        let k = 1 - exp(-dt * 7)
        var next = cores, moved = false
        for i in next.indices {
            let gap = CGFloat(v.cores[i]) - next[i]
            if abs(gap) > 0.002 { next[i] += gap * k; moved = true }
        }
        if moved { cores = next }
        if v.beats != beats { beats = v.beats; slide = 1 }
        if slide > 0 { slide = slide < 0.004 ? 0 : slide * exp(-dt * 6) }
    }
}

// MARK: - The icons card

@available(macOS 26, *)
struct Bead: Identifiable {
    let id: String
    var name: String
    var detail: String?
    var icon: NSImage
    var pos = CGPoint.zero, vel = CGVector.zero
    var scale: CGFloat = 0.1, scaleVel: CGFloat = 0
    var target = CGPoint.zero
}

/// The tucked-away icons, each on its own spring. Everything is in the card's coordinates.
@available(macOS 26, *)
@Observable @MainActor
final class Tray {
    /// In the deck the icons sit on a card; on the pane they run along its top edge.
    var pane = false
    var field: CGRect { pane ? CGRect(x: 20, y: 19, width: 290, height: 42 * CGFloat(paneRows)) : CGRect(x: 24, y: 168, width: 240, height: 164) }
    var paneRows: Int { min(4, max(1, (beads.count + acrossPane - 1) / acrossPane)) }
    private var acrossPane: Int { beads.count <= 8 ? max(5, beads.count) : beads.count <= 32 ? 8 : 12 }
    var beads: [Bead] = []
    var query = ""
    var focus: String?
    var held: String?
    var overBar = false
    @ObservationIgnored var pressed: String?
    @ObservationIgnored var byKeys = false
    @ObservationIgnored private var holdPoint = CGPoint.zero
    @ObservationIgnored private var pointer: CGPoint?
    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var clock: CGFloat = 0
    @ObservationIgnored var onFocus: ((Int) -> Void)?

    func matches(_ b: Bead) -> Bool {
        guard !query.isEmpty else { return true }
        if b.name.localizedStandardContains(query) { return true }
        return b.name.split(separator: " ").compactMap(\.first).map(String.init).joined().localizedStandardContains(query)
    }
    var shown: [Bead] { beads.filter(matches) }

    func open() {
        isOpen = true; clock = 0; query = ""; focus = nil; held = nil; pressed = nil; byKeys = false; overBar = false; layout()
        for i in beads.indices { beads[i].pos = CGPoint(x: beads[i].target.x, y: beads[i].target.y - 60); beads[i].vel = .zero; beads[i].scale = 0; beads[i].scaleVel = 0 }
    }
    func close() { isOpen = false; focus = nil; held = nil; pressed = nil }
    /// Every icon in its place at once.
    func arrive() { clock = 10; for i in beads.indices { beads[i].pos = beads[i].target; beads[i].scale = 1 } }

    // MARK: Layout

    var columns: Int { if pane { return acrossPane }; let n = beads.count; return n <= 8 ? 4 : n <= 15 ? 5 : n <= 24 ? 6 : n <= 40 ? 8 : 10 }
    var pitch: CGFloat { field.width / CGFloat(columns) }
    private var rise: CGFloat { pane ? 42 : min(pitch * 1.1, 66) }
    var side: CGFloat { pane ? min(34, pitch * 0.84) : min(50, pitch * 0.84) }
    private func layout() {
        for i in beads.indices {
            let at = CGPoint(x: field.minX + (CGFloat(i % columns) + 0.5) * pitch, y: field.minY + (CGFloat(i / columns) + 0.5) * rise)
            if beads[i].target != at { beads[i].target = at }
        }
    }

    // MARK: Physics

    func step(_ dt: CGFloat, calm: Bool) {
        guard isOpen, !beads.isEmpty else { return }
        clock += dt; layout()
        var b = beads, moved = false, left = dt
        while left > 0 {
            let h = min(left, 1 / 240); left -= h
            for i in b.indices {
                var goal = b[i].target, size: CGFloat = matches(b[i]) ? 1 : 0.34
                if !calm, clock < 0.3 + CGFloat(i) * 0.03 { continue }
                if b[i].id == held { goal = holdPoint; size = overBar ? 0.6 : 1.2 }
                else if held == nil, matches(b[i]) {
                    if let pointer, !byKeys {
                        let dx = b[i].target.x - pointer.x, dy = b[i].target.y - pointer.y, d = hypot(dx, dy)
                        let near = exp(-(d * d) / (pitch * pitch * 0.62))
                        size += 0.26 * near
                        if d > 1 { goal.x += dx / d * 7 * near * min(1, d / 24); goal.y += dy / d * 7 * near * min(1, d / 24) }
                    } else if b[i].id == focus { size = 1.24 }
                    if b[i].id == pressed { size *= 0.86 }
                }
                let k: CGFloat = b[i].id == held ? 1000 : 260, c: CGFloat = calm ? 2 * k.squareRoot() : b[i].id == held ? 50 : 19
                b[i].vel.dx += ((goal.x - b[i].pos.x) * k - b[i].vel.dx * c) * h; b[i].vel.dy += ((goal.y - b[i].pos.y) * k - b[i].vel.dy * c) * h
                b[i].pos.x += b[i].vel.dx * h; b[i].pos.y += b[i].vel.dy * h
                b[i].scaleVel += ((size - b[i].scale) * 320 - b[i].scaleVel * (calm ? 36 : 20)) * h
                b[i].scale = max(0, b[i].scale + b[i].scaleVel * h)
                if abs(b[i].vel.dx) + abs(b[i].vel.dy) > 0.4 || abs(b[i].scaleVel) > 0.004 { moved = true }
            }
        }
        if moved { beads = b }
    }

    // MARK: Input

    func bead(at p: CGPoint) -> Int? {
        beads.indices.filter { matches(beads[$0]) && abs(beads[$0].target.x - p.x) < pitch / 2 && abs(beads[$0].target.y - p.y) < (pane ? 21 : min(pitch * 0.55, 33)) }.first
    }
    func hover(_ p: CGPoint?) {
        pointer = p
        if p != nil { byKeys = false }
        guard held == nil else { return }
        setFocus(p.flatMap(bead(at:)))
    }
    func setFocus(_ i: Int?) {
        let id = i.map { beads[$0].id }
        guard id != focus else { return }
        focus = id
        if let i { onFocus?(i) }
    }
    /// Arrow keys. Returns false when there is nowhere to go that way.
    func move(_ by: Int) -> Bool {
        let list = beads.indices.filter { matches(beads[$0]) }
        guard !list.isEmpty else { return false }
        byKeys = true
        guard let at = list.firstIndex(where: { beads[$0].id == focus }) else { setFocus(list[0]); return true }
        guard list.indices.contains(at + by) else { return false }
        setFocus(list[at + by]); return true
    }
    func refocus() { byKeys = true; setFocus(query.isEmpty ? nil : beads.indices.first { matches(beads[$0]) }) }

    /// Dragging past a neighbour trades places with it.
    func drag(to p: CGPoint, overBar over: Bool) {
        holdPoint = p
        if overBar != over { overBar = over }
        guard let i = beads.firstIndex(where: { $0.id == held }), !over else { return }
        guard let j = beads.indices.first(where: { $0 != i && hypot(beads[$0].target.x - p.x, beads[$0].target.y - p.y) < pitch * 0.45 }) else { return }
        let b = beads.remove(at: i); beads.insert(b, at: j); layout()
    }
}
