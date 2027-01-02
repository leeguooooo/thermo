// Adapted from Khizarshah01/cloche (MIT), d553ed9. See Cloche-LICENSE.txt.
import SwiftUI

/// Cloche as one sheet of glass. Same readings and the same marks as the cards, in white, with one hot colour.
@available(macOS 26, *)
struct PaneView: View {
    let deck: Deck
    var glass = true
    private var pane: Pane { deck.pane }
    private let flat = false

    var body: some View {
        let s = pane.sheet, r = min(30, min(s.width, s.height) / 2)
        ZStack(alignment: .topLeading) {
            Color.clear
            sheet(r).frame(width: max(8, s.width), height: max(8, s.height)).position(x: s.midX, y: s.midY)
            ZStack(alignment: .topLeading) {
                Color.clear
                ForEach(pane.tiles) { Tile(tile: $0, deck: deck) }
                let b = PaneMap.settings(pane.rows), over = pane.pointer.map(b.contains) ?? false
                Image(systemName: "slider.horizontal.3").font(.system(size: 14, weight: .medium)).frame(width: b.width, height: b.height)
                    .background(Circle().fill(.white.opacity(over ? 0.24 : 0.12))).position(x: b.midX, y: b.midY)
                    .accessibilityElement().accessibilityLabel(L("Settings")).accessibilityAddTraits(.isButton)
                IconName(deck: deck)
                if let held = deck.tray.beads.first(where: { $0.id == deck.tray.held }) { BeadView(bead: held, tray: deck.tray) }
            }
            .frame(width: PaneMap.width, height: PaneMap.height(pane.rows))
            .mask(alignment: .topLeading) {
                // What is on the glass never shows outside it, except an icon being carried to the menu bar.
                RoundedRectangle(cornerRadius: r, style: .continuous).frame(width: max(8, s.width), height: max(8, s.height)).offset(x: s.minX - pane.home.x, y: s.minY - pane.home.y)
                if deck.tray.held != nil { Rectangle().frame(width: 2000, height: 2000).offset(x: -800, y: -800) }
            }
            .opacity(pane.content)
            .offset(x: pane.home.x, y: pane.home.y)
            if let hint = deck.hint, deck.isOpen {
                Text(hint).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).fixedSize().padding(.horizontal, 12).padding(.vertical, 6)
                    .background { if flat { Capsule().fill(.black.opacity(0.6)) } else { Color.clear.glassEffect(.regular.tint(.black.opacity(0.5)), in: .capsule) } }.opacity(pane.content).position(x: pane.full.midX, y: pane.full.maxY + 24)
            }
        }
        .foregroundStyle(.white)
    }
    @ViewBuilder private func sheet(_ r: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: r, style: .continuous)
        if glass, !flat { Color.clear.glassEffect(.regular.tint(.black.opacity(0.36)), in: .rect(cornerRadius: r, style: .continuous)) }
        else { shape.fill(.black.opacity(0.42)).overlay { shape.strokeBorder(.white.opacity(0.22), lineWidth: 1) } }
    }
}

@available(macOS 26, *)
private struct BeadView: View {
    let bead: Bead, tray: Tray
    var body: some View {
        Image(nsImage: bead.icon).resizable().interpolation(.high).frame(width: tray.side, height: tray.side)
            .shadow(color: .black.opacity(0.28), radius: bead.id == tray.held ? 11 : 3, y: bead.id == tray.held ? 8 : 2)
            .scaleEffect(max(0.001, bead.scale)).opacity(tray.matches(bead) ? 1 : 0.3).position(bead.pos)
            .accessibilityElement().accessibilityLabel(bead.name).accessibilityAddTraits(.isButton)
    }
}

@available(macOS 26, *)
private func big(_ s: String, _ size: CGFloat) -> some View { Text(s).font(.system(size: size, weight: .light)).tracking(-size * 0.045).lineLimit(1).contentTransition(.opacity) }
@available(macOS 26, *)
private func small(_ s: String) -> some View { Text(s).font(.system(size: 11.5, weight: .medium)).monospacedDigit().opacity(0.8).lineLimit(1) }

// MARK: - Words the tiles share

@available(macOS 26, *)
@MainActor private enum Say {
    static func memory(_ v: Vitals) -> String { v.pressure >= 4 ? L("Full") : v.pressure >= 2 ? L("Tight") : L("Fine") }
    static func cpu(_ v: Vitals) -> String { v.load < 0.35 ? L("Calm") : v.load < 0.7 ? L("Busy") : L("Flat out") }
    static func used(_ v: Vitals) -> String { L("%@ of %d GB", gb(v.memory.used, Vitals.gib), Int(v.memory.total / Vitals.gib)) }
    static func disk(_ v: Vitals) -> String {
        let t = v.diskTotal / 1e9, f = v.diskFree / 1e9
        let usedGB = Int((t - f).rounded()), totalGB = Int(t.rounded())
        return t > 0 && f / t < 0.1 ? L("Getting low: %d of %d GB used", usedGB, totalGB) : L("%d of %d GB used", usedGB, totalGB)
    }
}

// MARK: - A tile in its three forms: at rest, opened, and folded into the dock

@available(macOS 26, *)
private struct Tile: View {
    let tile: PaneTile, deck: Deck
    var body: some View {
        let f = tile.frame, s = tile.suit, pane = deck.pane
        let over = tile.full < 0.5 && s != .icons && (pane.pointer.map(f.contains) ?? false)
        ZStack(alignment: .topLeading) {
            Color.white.opacity(0.09)
            if !deck.vitals.ready(s) {
                VStack { Text(s.name); Text("—") }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tile.tile > 0.5 { Small(tile: tile, deck: deck).opacity(late(tile.tile)) }
            if deck.vitals.ready(s), tile.full > 0.01 { Full(suit: s, deck: deck, reveal: tile.full * tile.wind).frame(width: PaneMap.inner, height: PaneMap.region).opacity(late(tile.full)) }
            if deck.vitals.ready(s), tile.chip > 0.5 { chip.frame(width: max(1, f.width), height: max(1, f.height)).opacity(late(tile.chip)) }
        }
        .frame(width: max(1, f.width), height: max(1, f.height), alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: min(22, f.height / 2), style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: min(22, f.height / 2), style: .continuous).strokeBorder(.white.opacity(over ? 0.38 : 0), lineWidth: 1).animation(.easeOut(duration: 0.12), value: over) }
        .opacity(Double(min(1, tile.wind * 2.2)))
        .offset(y: (1 - min(1, tile.wind * 1.6)) * 12)
        .position(x: f.midX, y: f.midY)
        .accessibilityElement(children: s == .icons ? .contain : .ignore).accessibilityLabel("\(s.name), \(word)").accessibilityAddTraits(.isButton)
    }
    /// The old words are gone before the new ones come, so they never lie on top of each other.
    private func late(_ k: CGFloat) -> Double { Double(max(0, k * 2 - 1)) }
    private var word: String {
        let v = deck.vitals
        return switch tile.suit {
        case .icons: "\(deck.tray.beads.count)"
        case .storage: "\(Int((v.diskFree / 1e9).rounded())) GB"
        case .memory: Say.memory(v)
        case .cpu: Say.cpu(v)
        case .network: NetworkFace.answer(v).0
        case .access: !deck.access.readable ? L("Unavailable") : L("%d apps", deck.access.clients.count)
        }
    }
    private var chip: some View {
        VStack(spacing: 0) {
            Text(tile.suit.name).font(.system(size: 9.5, weight: .semibold)).opacity(0.72)
            Text(word).font(.system(size: 15, weight: .regular)).tracking(-0.5).lineLimit(1).minimumScaleFactor(0.55)
        }
        .padding(.horizontal, 6)
    }
}

@available(macOS 26, *)
private struct Small: View {
    let tile: PaneTile, deck: Deck
    var body: some View {
        let v = deck.vitals, t = tile.wind, size = PaneMap.place(tile.suit, focus: nil, rows: deck.pane.rows).0.size
        Group {
            switch tile.suit {
            case .icons: icons
            case .memory:
                VStack(spacing: 9) {
                    ZStack {
                        Petals(vitals: v, reveal: t, over: nil).frame(width: 120, height: 120)
                        VStack(spacing: 0) { big(Say.memory(v), 28); small(Say.used(v)) }
                    }
                    if let h = v.biggest.first { AppLine(hog: h, amount: "\(max(1, Int((h.amount / Vitals.gib).rounded()))) GB", over: false, icon: 19).padding(.horizontal, 1) }
                }
                .padding(.horizontal, 11).padding(.top, 13)
            case .cpu:
                VStack(alignment: .leading, spacing: 1) { big(Say.cpu(v), 28); small(v.warmth == nil ? L("%d%% in use", Int((v.load * 100 * t).rounded())) : L("%d%% in use, warm", Int((v.load * 100 * t).rounded()))); Spacer(minLength: 0)
                    Ticks(value: v.load, count: 28, reveal: t, colour: .white).frame(height: 8) }.padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 11)
            case .storage:
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) { big("\(Int((v.diskFree / 1e9 * t).rounded()))", 28).monospacedDigit(); Text(L("GB free")).font(.system(size: 12.5, weight: .medium)) }
                    Spacer(minLength: 0)
                    Dots(vitals: v, reveal: t, count: 88, pointer: nil).frame(height: 24)
                }.padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 11)
            case .network:
                let a = NetworkFace.answer(v)
                HStack(spacing: 13) {
                    VStack(alignment: .leading, spacing: 1) { big(a.0, 27).minimumScaleFactor(0.7); small(now) }.frame(width: 98, alignment: .leading)
                    Lines(vitals: v, gauges: deck.gauges, reveal: t, count: 38, over: nil)
                }.padding(.horizontal, 12).padding(.vertical, 9)
            case .access:
                let new = deck.access.fresh
                HStack(spacing: 8) {
                    HStack(spacing: -7) { ForEach(Posts.shown(deck.access).prefix(3)) { c in if let p = c.path { Image(nsImage: Pictures.of(p)).resizable().frame(width: 23, height: 23) } } }
                    Text(!deck.access.readable ? L("Unavailable") : new.isEmpty ? AccessFace.count(deck.access.clients.count) : L("%@ is new", new[0].name)).font(.system(size: 12.5, weight: .medium)).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(new.isEmpty ? .white : Tone.ember)
                    Spacer(minLength: 0)
                }.padding(.horizontal, 12).frame(maxHeight: .infinity)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
    private var now: String { if case .online = deck.vitals.reach { return L("%@ down", NetworkFace.speed(deck.vitals.down)) }; return deck.vitals.reach == .checking ? L("One moment") : L("Click to see why") }
    private var icons: some View {
        let tray = deck.tray
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(tray.beads) { if $0.id != tray.held { BeadView(bead: $0, tray: tray) } }.offset(x: -PaneMap.pad, y: -PaneMap.pad)
            if tray.beads.isEmpty { small(L("No icons tucked away")).position(x: PaneMap.inner / 2, y: PaneMap.iconsHeight(deck.pane.rows) / 2) }
        }
    }
}

/// Words appear only when they are needed: the name of the icon pointed at, what has been typed, where a dragged icon will land.
@available(macOS 26, *)
private struct IconName: View {
    let deck: Deck
    @State private var wide: CGFloat = 0
    var body: some View {
        let tray = deck.tray, b = tray.beads.first { $0.id == (tray.held ?? tray.focus) }
        let text = tray.overBar ? L("Let go to keep it in the menu bar") : tray.held != nil ? nil : b.map { b in b.detail.map { "\(b.name), \($0)" } ?? b.name }
            ?? (tray.query.isEmpty ? nil : tray.shown.isEmpty ? L("No icon called “%@”", tray.query) : tray.query)
        if let text {
            let low = b.map { $0.target.y + 31 } ?? PaneMap.pad + PaneMap.iconsHeight(deck.pane.rows) + 4
            let x = tray.overBar ? PaneMap.width / 2 : b?.target.x ?? PaneMap.width / 2
            Text(text).font(.system(size: 12, weight: .semibold)).lineLimit(1).frame(maxWidth: PaneMap.width - 50).fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color(white: 0.1).opacity(0.92)).strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { wide = $0 }
                .position(x: min(max(x, wide / 2 + 8), PaneMap.width - wide / 2 - 8), y: low)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Opened

@available(macOS 26, *)
private struct Full: View {
    let suit: Suit, deck: Deck, reveal: CGFloat
    var body: some View {
        let q = deck.pane.pointer.map(deck.pane.inside), v = deck.vitals
        ZStack(alignment: .topLeading) {
            Color.clear
            Text(suit.name).font(.system(size: 14, weight: .semibold)).offset(x: 16, y: 13)
            tool("arrow.up.right", PaneMap.source, q, L("Open %@ in macOS", suit.name)); tool("xmark", PaneMap.back, q, L("Back"))
            switch suit {
            case .memory: memory(v, q)
            case .cpu: cpu(v, q)
            case .storage: storage(v, q)
            case .network: network(v, q)
            case .access: access(q)
            case .icons: EmptyView()
            }
        }
    }
    private func tool(_ name: String, _ r: CGRect, _ q: CGPoint?, _ label: String) -> some View {
        Image(systemName: name).font(.system(size: 12, weight: .semibold)).frame(width: r.width, height: r.height)
            .background(Circle().fill(.white.opacity(q.map(r.contains) == true ? 0.24 : 0.1))).position(x: r.midX, y: r.midY).accessibilityLabel(label)
    }
    private func answer(_ word: String, _ unit: String?, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) { big(word, 48).monospacedDigit(); if let unit { Text(unit).font(.system(size: 16, weight: .medium)) } }.minimumScaleFactor(0.6)
            Text(note).font(.system(size: 13, weight: .medium)).monospacedDigit().opacity(0.85).lineLimit(1).offset(x: 2)
        }
        .frame(width: 280, height: 74, alignment: .topLeading).offset(x: 15, y: 27)
    }
    private func rows(_ list: [Vitals.Hog], _ q: CGPoint?, _ amount: @escaping (Vitals.Hog) -> String, ticks: Bool = false) -> some View {
        let over = q.flatMap { PaneMap.row(at: $0, suit) }.flatMap { list.indices.contains($0) ? $0 : nil }
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(Array(list.enumerated()), id: \.element.id) { i, h in
                let b = PaneMap.row(suit, i)
                VStack(spacing: 5) {
                    AppLine(hog: h, amount: amount(h), over: over == i)
                    if ticks { Ticks(value: h.amount * 2, count: 50, reveal: reveal * 1.3 - CGFloat(i) * 0.1, colour: i == 0 ? Tone.ember : .white).frame(height: 8) }
                }
                .padding(.horizontal, 10).frame(width: b.width, height: b.height)
                .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(.white.opacity(over == i ? 0.14 : 0)))
                .position(x: b.midX, y: b.midY)
            }
        }
    }
    private func pill<V: View>(_ q: CGPoint?, _ on: Bool = true, @ViewBuilder _ v: () -> V) -> some View {
        let r = PaneMap.button, press = on && q.map(r.contains) == true
        return v().font(.system(size: 13.5, weight: .semibold)).frame(width: r.width, height: r.height)
            .background(Capsule().fill(.white.opacity(press ? 0.3 : on ? 0.19 : 0.08)))
            .scaleEffect(press ? 1.015 : 1).animation(.spring(duration: 0.25, bounce: 0.4), value: press).position(x: r.midX, y: r.midY)
    }

    @ViewBuilder private func memory(_ v: Vitals, _ q: CGPoint?) -> some View {
        let over = q.flatMap { PaneMap.row(at: $0, .memory) }.flatMap { v.biggest.indices.contains($0) ? $0 : nil }
        Petals(vitals: v, reveal: reveal, over: over).frame(width: 116, height: 116).position(x: 76, y: 97)
        VStack(alignment: .leading, spacing: 2) {
            big(Say.memory(v), 42)
            Text(Say.used(v)).font(.system(size: 13, weight: .medium)).monospacedDigit()
            if v.pressure >= 2 { small(v.pressure >= 4 ? L("Quit something big") : L("Getting crowded")) }
        }.frame(width: 140, alignment: .leading).position(x: 222, y: 97)
        rows(v.biggest, q) { "\(gb($0.amount, Vitals.gib)) GB" }
    }
    @ViewBuilder private func cpu(_ v: Vitals, _ q: CGPoint?) -> some View {
        let pct = Int((v.load * 100 * min(1, reveal)).rounded())
        answer(Say.cpu(v), nil, v.warmth.map { L("%d%% in use, %@", pct, $0) } ?? L("%d%% in use", pct))
        rows(v.busiest, q, { $0.amount < 0.095 ? String(format: "%.1f%%", $0.amount * 100) : "\(Int(($0.amount * 100).rounded()))%" }, ticks: true)
    }
    @ViewBuilder private func storage(_ v: Vitals, _ q: CGPoint?) -> some View {
        answer("\(Int((v.diskFree / 1e9 * min(1, reveal)).rounded()))", L("GB free"), Say.disk(v))
        Dots(vitals: v, reveal: reveal, count: nil, pointer: q.map { CGPoint(x: $0.x - 16, y: $0.y - 110) }).frame(width: 276, height: 127).offset(x: 16, y: 110)
    }
    @ViewBuilder private func network(_ v: Vitals, _ q: CGPoint?) -> some View {
        let a = NetworkFace.answer(v), ok = v.reach != .unplugged && v.reach != .stuck, list = Rows.list(.network, v)
        let line = q.flatMap { $0.y > 101 && $0.y < 146 && $0.x > 16 && $0.x < 292 ? min(Vitals.span - 1, Int(($0.x - 16) / 276 * CGFloat(Vitals.span))) : nil }
        if v.testing || (v.fresh && line == nil), let m = v.testing ? v.down * 8 / 1e6 : v.speed?.mbps {
            answer(m < 9.95 ? String(format: "%.1f", m) : "\(Int(m.rounded()))", "Mbps", v.testing ? L("Testing your download speed") : NetworkFace.meaning(m))
        } else {
            answer(a.0, nil, line.map { L("%d s ago: %@ down, %@ up", (Vitals.span - 1 - $0) * Int(Vitals.beat), NetworkFace.speed(v.downs[$0]), NetworkFace.speed(v.ups[$0])) } ?? a.1)
        }
        Lines(vitals: v, gauges: deck.gauges, reveal: reveal, count: Vitals.span, over: line).frame(width: 276, height: 40).offset(x: 16, y: 104)
        rows(list, q) { NetworkFace.speed($0.amount) }
        if list.isEmpty { small(ok ? L("No app is using it right now") : " ").position(x: 154, y: 174) }
        pill(q, ok && !v.testing) { Label(v.testing ? L("Testing") : v.fresh ? L("Test again") : L("Test my speed"), systemImage: "gauge.with.dots.needle.67percent").opacity(ok ? 1 : 0.5) }
    }
    @ViewBuilder private func access(_ q: CGPoint?) -> some View {
        let a = deck.access, list = Posts.shown(a), over = q.flatMap { Posts.at($0, list.count, in: PaneMap.posts) }, new = a.fresh
        if let over { answer(list[over].name, nil, AccessFace.story(list[over])) }
        else { answer("\(new.isEmpty ? a.clients.count : new.count)", new.isEmpty ? (a.clients.count == 1 ? L("app") : L("apps")) : (new.count == 1 ? L("new app") : L("new apps")),
                      !new.isEmpty ? L("%@ got access", new[0].name) : !a.readable ? L("Unavailable") : a.clients.isEmpty ? L("No app is reaching into others") : L("Can control your Mac")) }
        PostsView(access: a, field: PaneMap.posts, reveal: reveal, over: over, ink: .white)
        pill(q) { HStack { Text(L("Privacy settings")); Spacer(); Image(systemName: "arrow.up.right") }.padding(.leading, 18).padding(.trailing, 8) }
    }
}

// MARK: - Instruments

/// One petal, one gigabyte. The orange ones belong to the app pointed at, or else the biggest.
@available(macOS 26, *)
private struct Petals: View {
    let vitals: Vitals, reveal: CGFloat, over: Int?
    var body: some View {
        let m = vitals.memory, gib = Vitals.gib, list = vitals.biggest
        let step = [1.0, 2, 4, 8, 16].first { m.total / gib / $0 <= 48 } ?? 32
        let n = max(1, Int((m.total / gib / step).rounded())), used = min(n, Int((m.used / gib / step).rounded()))
        let its = list.isEmpty ? 0 : min(used, Int((list[min(over ?? 0, list.count - 1)].amount / gib / step).rounded()))
        Canvas { ctx, s in
            let d = s.width, w = min(d * 0.045, d * 0.72 * .pi / CGFloat(n) * 0.5)
            for i in 0..<n {
                let t = pop((reveal - CGFloat(i) / CGFloat(n) * 0.68) / 0.3), len = max(w, d * 0.14 * t)
                var c = ctx; c.translateBy(x: d / 2, y: s.height / 2); c.rotate(by: .degrees((Double(i) + 0.5) / Double(n) * 360))
                c.fill(Path(roundedRect: CGRect(x: -w / 2, y: -d * 0.36 - len, width: w, height: len), cornerRadius: w / 2), with: .color(t < 0.02 || i >= used ? .white.opacity(0.24) : i < its ? Tone.ember : .white))
            }
        }
    }
}
@available(macOS 26, *)
private struct Ticks: View {
    let value: Double, count: Int, reveal: CGFloat, colour: Color
    var body: some View {
        Canvas { ctx, s in
            let p = s.width / CGFloat(count), lit = CGFloat((min(1, value) * Double(count)).rounded()) * min(1, max(0, reveal))
            for i in 0..<count { ctx.fill(Path(roundedRect: CGRect(x: CGFloat(i) * p, y: 0, width: p * 0.5, height: s.height), cornerRadius: p * 0.25), with: .color(CGFloat(i) < lit ? colour : .white.opacity(0.24))) }
        }
    }
}
/// What is free lies on top, in orange. Without a count, one dot is one gigabyte.
@available(macOS 26, *)
private struct Dots: View {
    let vitals: Vitals, reveal: CGFloat, count: Int?, pointer: CGPoint?
    var body: some View {
        Canvas { ctx, s in
            let total = vitals.diskTotal / 1e9, step = [1.0, 2, 4, 5, 10, 20, 50].first { total / $0 <= 520 } ?? 100
            let n = count ?? Int((total / step).rounded())
            guard n > 0, total > 0 else { return }
            let open = min(n, max(1, Int((vitals.diskFree / vitals.diskTotal * Double(n)).rounded())))
            var cols = 1; while cols < n && CGFloat((n + cols - 1) / cols) * s.width / CGFloat(cols) > s.height { cols += 1 }
            let p = s.width / CGFloat(cols), rows = (n + cols - 1) / cols
            for i in 0..<n {
                let up = CGFloat(i / cols), free = i >= n - open, t = pop((reveal - up / CGFloat(rows) * 0.6) / 0.35)
                guard t > 0.01 else { continue }
                var c = CGPoint(x: (CGFloat(i % cols) + 0.5) * p, y: s.height - (up + 0.5) * p - (1 - t) * 18), r = p * (free ? 0.35 : 0.24) * t
                if let q = pointer { let dx = c.x - q.x, dy = c.y - q.y, k = exp(-(dx * dx + dy * dy) / 560), d = max(1, hypot(dx, dy)); r *= 1 + k; c.x += dx / d * 4 * k; c.y += dy / d * 4 * k }
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), with: .color(free ? Tone.ember : .white.opacity(0.55)))
            }
        }
    }
}
@available(macOS 26, *)
private struct Lines: View {
    let vitals: Vitals, gauges: Gauges, reveal: CGFloat, count: Int, over: Int?
    var body: some View {
        Canvas { ctx, s in
            let from = Vitals.span - count, most = max(30_000, vitals.downs.suffix(count).max() ?? 0, vitals.ups.suffix(count).max() ?? 0), p = s.width / CGFloat(count), y = s.height * 0.6
            var c = ctx; c.clip(to: Path(CGRect(origin: .zero, size: s)))
            for i in 0..<count {
                let t = pop((reveal - CGFloat(count - 1 - i) / CGFloat(count) * 0.6) / 0.4), x = (CGFloat(i) + 0.5 + gauges.slide) * p, w: CGFloat = over == i ? 2.8 : 1.9, k = over == i ? 1 : 0.5 + 0.5 * CGFloat(i) / CGFloat(count)
                let a = max(1.8, sqrt(vitals.downs[from + i] / most) * (y - 3)) * t, b = max(1.8, sqrt(vitals.ups[from + i] / most) * (s.height - y - 3)) * t
                c.fill(Path(roundedRect: CGRect(x: x - w / 2, y: y - 1.5 - a, width: w, height: a), cornerRadius: w / 2), with: .color(.white.opacity(k)))
                c.fill(Path(roundedRect: CGRect(x: x - w / 2, y: y + 1.5, width: w, height: b), cornerRadius: w / 2), with: .color(Tone.ember.opacity(k)))
            }
        }
    }
}
