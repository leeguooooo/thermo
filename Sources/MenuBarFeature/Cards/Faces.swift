// Adapted from Khizarshah01/cloche (MIT), d553ed9. See Cloche-LICENSE.txt.
import SwiftUI

/// Each card answers one question, names who is behind the answer, and lets you act on it.
/// Every mark stands for one real thing: a gigabyte, a percent, two seconds.
@available(macOS 26, *)
enum Tone {
    static let ink = Color(red: 0.045, green: 0.048, blue: 0.055)
    static let paper = Color(red: 0.985, green: 0.985, blue: 0.975)
    static let ember = Color(red: 1.0, green: 0.325, blue: 0.12)
    static let citron = Color(red: 0.86, green: 0.96, blue: 0.27)
    static let sky = Color(red: 0.66, green: 0.79, blue: 1.0)
    static let blush = Color(red: 1.0, green: 0.70, blue: 0.82)
    static func fill(_ s: Suit) -> Color { [paper, ink, sky, ember, citron, blush][s.rawValue] }
    static func text(_ s: Suit) -> Color { s == .storage ? .white : ink }
}

@available(macOS 26, *)
struct Face: View {
    let card: Card
    let deck: Deck
    var body: some View {
        Group {
            if !deck.vitals.ready(card.suit) {
                VStack { Head(suit: card.suit); Spacer(); Text(L("Unavailable")); Spacer() }
            } else { switch card.suit {
            case .icons: IconsFace(card: card, tray: deck.tray)
            case .storage: StorageFace(card: card, vitals: deck.vitals)
            case .memory: MemoryFace(card: card, vitals: deck.vitals)
            case .cpu: CPUFace(card: card, vitals: deck.vitals)
            case .network: NetworkFace(card: card, vitals: deck.vitals, gauges: deck.gauges)
            case .access: AccessFace(card: card, access: deck.access)
            } }
        }
        .foregroundStyle(Tone.text(card.suit))
        .frame(width: Deck.size.width, height: Deck.size.height, alignment: .topLeading)
    }
}

// MARK: - Shared parts

@available(macOS 26, *)
private struct Head: View {
    let suit: Suit
    var body: some View {
        HStack {
            Text(suit.name).font(.system(size: 16, weight: .semibold))
            Spacer()
            Image(systemName: suit == .icons ? "slider.horizontal.3" : "arrow.up.right").font(.system(size: 15, weight: .medium))
        }
        .padding(.horizontal, 28).padding(.top, 25)
    }
}

/// The big figure, with its unit sitting on the same baseline.
@available(macOS 26, *)
private struct Figure: View {
    let value: String, unit: String
    var size: CGFloat = 88
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: size * 0.09) {
            Text(value).font(.system(size: size, weight: .light)).tracking(-size * 0.055).monospacedDigit()
            Text(unit).font(.system(size: 17, weight: .medium))
        }
        .lineLimit(1).fixedSize()
    }
}

/// The answer in a word, standing where the other cards have their number.
@available(macOS 26, *)
private struct Answer: View {
    let word: String, note: String
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(word).font(.system(size: 64, weight: .light)).tracking(-3.2).lineLimit(1).minimumScaleFactor(0.6)
                .frame(width: 240, height: 105, alignment: .bottomLeading).offset(y: -5)
                .contentTransition(.opacity).animation(.easeOut(duration: 0.25), value: word)
            Note(text: note).frame(width: 236, alignment: .leading).offset(x: 3, y: -7)
        }
        .offset(x: 25, y: 48)
    }
}

/// Apps on a card sit in rows, and a row can be clicked. The window and the drawing share these places.
@available(macOS 26, *)
enum Rows {
    static func count(_ s: Suit) -> Int { s == .cpu || s == .memory ? 3 : s == .network ? 2 : 0 }
    static func rect(_ s: Suit, _ i: Int) -> CGRect {
        switch s {
        case .cpu: CGRect(x: 14, y: 167 + CGFloat(i) * 54, width: 260, height: 52)
        case .memory: CGRect(x: 18, y: 237 + CGFloat(i) * 31, width: 252, height: 30)
        default: CGRect(x: 18, y: 216 + CGFloat(i) * 32, width: 252, height: 31)
        }
    }
    static let speed = CGRect(x: 36, y: 288, width: 216, height: 38)
    static func at(_ p: CGPoint, _ s: Suit) -> Int? { (0..<count(s)).first { rect(s, $0).contains(p) } }
    @MainActor static func list(_ s: Suit, _ v: Vitals) -> [Vitals.Hog] { s == .cpu ? v.busiest : s == .memory ? v.biggest : s == .network ? Array(v.chattiest.prefix(2)) : [] }
}

@available(macOS 26, *)
@MainActor enum Pictures {
    private static var kept: [String: NSImage] = [:]
    static func of(_ path: String) -> NSImage {
        if let i = kept[path] { return i }
        let i = NSWorkspace.shared.icon(forFile: path); kept[path] = i; return i
    }
}

/// One app: who, how much, and dots at the end when it can be clicked.
@available(macOS 26, *)
struct AppLine: View {
    let hog: Vitals.Hog, amount: String, over: Bool
    var icon: CGFloat = 20
    var body: some View {
        HStack(spacing: 9) {
            Group {
                if let p = hog.path { Image(nsImage: Pictures.of(p)).resizable().interpolation(.high) }
                else { Image(systemName: "apple.logo").font(.system(size: icon * 0.78, weight: .medium)) }
            }
            .frame(width: icon, height: icon)
            Text(hog.name).font(.system(size: 13.5, weight: .medium)).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 6)
            Text(amount).font(.system(size: 13.5, weight: .medium)).monospacedDigit().fixedSize()
            if over { Image(systemName: "ellipsis").font(.system(size: 12, weight: .bold)).frame(width: 14) }
        }
    }
}
@available(macOS 26, *)
private struct RowGlow: View {
    let suit: Suit, i: Int
    var body: some View { let b = Rows.rect(suit, i)
        RoundedRectangle(cornerRadius: min(15, b.height / 2), style: .continuous).fill(Tone.ink.opacity(0.1)).frame(width: b.width, height: b.height).position(x: b.midX, y: b.midY) }
}

@available(macOS 26, *)
private struct Note: View {
    let text: String
    var body: some View { Text(text).font(.system(size: 13, weight: .medium)).monospacedDigit().lineLimit(1).truncationMode(.tail).opacity(0.78) }
}

@available(macOS 26, *)
func pop(_ t: CGFloat) -> CGFloat { let x = min(1, max(0, t)) - 1; return 1 + 2.2 * x * x * x + 1.2 * x * x }   // lands a touch past its size
@available(macOS 26, *)
func gb(_ bytes: Double, _ unit: Double) -> String { let v = bytes / unit; return v < 9.95 ? String(format: "%.1f", v) : String(Int(v.rounded())) }

// MARK: - Icons: one tile, one app

@available(macOS 26, *)
private struct IconsFace: View {
    let card: Card
    let tray: Tray
    var body: some View {
        let subject = tray.beads.first { $0.id == (tray.held ?? tray.focus) }
        ZStack(alignment: .topLeading) {
            Head(suit: .icons)
            Group {
                if let b = subject {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(b.name).font(.system(size: 34, weight: .regular)).tracking(-1.1).lineLimit(2).minimumScaleFactor(0.6)
                        Note(text: tray.overBar ? L("Let go to keep it in the menu bar") : tray.held != nil ? L("Drag it up to the menu bar, or reorder") : b.detail ?? L("Click to open"))
                    }
                } else if !tray.query.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tray.query).font(.system(size: 34, weight: .regular)).tracking(-1.1).lineLimit(1)
                        Note(text: L("No icon with that name"))
                    }
                } else {
                    Figure(value: "\(Int((CGFloat(tray.beads.count) * min(1, card.reveal * 1.02)).rounded()))", unit: tray.beads.count == 1 ? L("icon") : L("icons"))
                }
            }
            .frame(width: 236, height: 98, alignment: .bottomLeading)
            .offset(x: 26, y: 52)
            ForEach(tray.beads) { b in
                if b.id != tray.held { tile(b) }
            }
            if let b = tray.beads.first(where: { $0.id == tray.held }) { tile(b) }
        }
    }
    private func tile(_ b: Bead) -> some View {
        Image(nsImage: b.icon).resizable().interpolation(.high)
            .frame(width: tray.side, height: tray.side)
            .shadow(color: .black.opacity(0.2), radius: b.id == tray.held ? 12 : 3, y: b.id == tray.held ? 9 : 2)
            .scaleEffect(max(0.001, b.scale))
            .opacity(tray.matches(b) ? 1 : 0.35)
            .position(b.pos)
            .accessibilityElement().accessibilityLabel(b.name).accessibilityAddTraits(.isButton)
    }
}

// MARK: - Storage: one dot, one gigabyte

@available(macOS 26, *)
private struct StorageFace: View {
    let card: Card
    let vitals: Vitals
    nonisolated static let field = CGRect(x: 25, y: 170, width: 238, height: 160)

    var body: some View {
        let total = vitals.diskTotal / 1e9, free = vitals.diskFree / 1e9
        let step = [1.0, 2, 4, 5, 10, 20, 50].first { total / $0 <= 520 } ?? 100
        let over = card.pointer.map { Self.field.insetBy(dx: -6, dy: -6).contains($0) } ?? false
        ZStack(alignment: .topLeading) {
            Head(suit: .storage)
            VStack(alignment: .leading, spacing: 0) {
                Figure(value: free * card.reveal < 9.95 && card.reveal >= 1 ? String(format: "%.1f", free) : "\(Int((free * card.reveal).rounded()))", unit: L("GB free"))
                let usedGB = Int((total - free).rounded()), totalGB = Int(total.rounded())
                let diskNote = total > 0 && free / total < 0.1 ? L("Getting low: %d of %d GB used", usedGB, totalGB) : L("%d of %d GB used", usedGB, totalGB)
                Note(text: over ? (step == 1 ? L("Each dot is 1 gigabyte") : L("Each dot is %d gigabytes", Int(step))) : diskNote).offset(x: 3, y: -7)
            }
            .offset(x: 25, y: 48)
            Canvas { ctx, _ in
                let n = Int((total / step).rounded()), open = min(n, Int((free / step).rounded()))
                guard n > 0 else { return }
                var cols = 1
                while CGFloat((n + cols - 1) / cols) * Self.field.width / CGFloat(cols) > Self.field.height { cols += 1 }
                let p = Self.field.width / CGFloat(cols), rows = (n + cols - 1) / cols
                for i in 0..<n {
                    // Used space settles at the bottom; what is free lies on top.
                    let row = rows - 1 - i / cols, col = i % cols, isFree = i >= n - open
                    var c = CGPoint(x: Self.field.minX + (CGFloat(col) + 0.5) * p, y: Self.field.maxY - (CGFloat(rows - 1 - row) + 0.5) * p)
                    let wait = (CGFloat(rows - 1 - row) / CGFloat(rows)) * 0.55 + abs(CGFloat(col) - CGFloat(cols) / 2) / CGFloat(cols) * 0.18
                    let t = pop((card.reveal - wait) / 0.27)
                    guard t > 0.01 else { continue }
                    c.y -= (1 - t) * 26
                    var r = p * (isFree ? 0.36 : 0.25)
                    if let q = card.pointer {
                        let dx = c.x - q.x, dy = c.y - q.y, d2 = dx * dx + dy * dy, near = exp(-d2 / 620)
                        r *= 1 + 1.15 * near
                        let d = max(1, d2.squareRoot()); c.x += dx / d * 5 * near; c.y += dy / d * 5 * near
                    }
                    r *= t
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), with: .color(isFree ? Tone.ember : .white.opacity(0.42)))
                }
            }
        }
    }
}

// MARK: - Memory: is it a problem, and who has it?

@available(macOS 26, *)
private struct MemoryFace: View {
    let card: Card
    let vitals: Vitals
    private static let hub = CGPoint(x: 144, y: 147)

    var body: some View {
        let m = vitals.memory, gib = Vitals.gib, list = vitals.biggest
        let step = [1.0, 2, 4, 8, 16].first { m.total / gib / $0 <= 48 } ?? 32
        let n = max(1, Int((m.total / gib / step).rounded())), used = min(n, Int((m.used / gib / step).rounded()))
        let over = card.pointer.flatMap { Rows.at($0, .memory) }.flatMap { list.indices.contains($0) ? $0 : nil }
        // The petals in orange are the app's own: the one pointed at, or else the biggest.
        let its = list.isEmpty ? 0 : min(used, Int((list[over ?? 0].amount / gib / step).rounded()))
        ZStack(alignment: .topLeading) {
            Head(suit: .memory)
            Canvas { ctx, _ in
                let inner: CGFloat = 54, width = min(9.5, 2 * .pi * inner / CGFloat(n) * 0.6)
                for i in 0..<n {
                    let t = pop((card.reveal - CGFloat(i) / CGFloat(n) * 0.68) / 0.3), length = max(width, 27 * t)
                    var c = ctx
                    c.translateBy(x: Self.hub.x, y: Self.hub.y); c.rotate(by: .degrees((Double(i) + 0.5) / Double(n) * 360))
                    c.fill(Path(roundedRect: CGRect(x: -width / 2, y: -inner - length, width: width, height: length), cornerRadius: width / 2),
                           with: .color(t < 0.02 || i >= used ? Tone.ink.opacity(0.13) : i < its ? Tone.ember : Tone.ink))
                }
            }
            VStack(spacing: 1) {
                Text(vitals.pressure >= 4 ? L("Full") : vitals.pressure >= 2 ? L("Tight") : L("Fine")).font(.system(size: 33, weight: .light)).tracking(-1.3)
                Text(L("%@ of %d GB", gb(m.used, gib), Int(m.total / gib))).font(.system(size: 12, weight: .medium)).monospacedDigit().opacity(0.8)
            }
            .fixedSize().position(Self.hub)
            if let over { RowGlow(suit: .memory, i: over) }
            ForEach(Array(list.enumerated()), id: \.element.id) { i, h in
                let b = Rows.rect(.memory, i)
                AppLine(hog: h, amount: "\(gb(h.amount, gib)) GB", over: over == i).frame(width: b.width - 24).position(x: b.midX, y: b.midY).opacity(card.reveal)
            }
        }
    }
}

// MARK: - CPU: is it struggling, and who is doing it?

@available(macOS 26, *)
private struct CPUFace: View {
    let card: Card
    let vitals: Vitals
    var body: some View {
        let list = vitals.busiest, load = vitals.load
        let over = card.pointer.flatMap { Rows.at($0, .cpu) }.flatMap { list.indices.contains($0) ? $0 : nil }
        // One tick is one percent of the whole Mac, unless someone needs more than the row can hold.
        let most = (list.map(\.amount).max() ?? 0) * 100, step = [1.0, 2, 3].first { most / $0 <= 40 } ?? 3
        ZStack(alignment: .topLeading) {
            Head(suit: .cpu)
            let pct = Int((load * 100 * card.reveal).rounded())
            Answer(word: load < 0.35 ? L("Calm") : load < 0.7 ? L("Busy") : L("Flat out"), note: vitals.warmth.map { L("%d%% in use, %@", pct, $0) } ?? L("%d%% in use", pct))
            if let over { RowGlow(suit: .cpu, i: over) }
            ForEach(Array(list.enumerated()), id: \.element.id) { i, h in
                let b = Rows.rect(.cpu, i)
                VStack(alignment: .leading, spacing: 6) {
                    AppLine(hog: h, amount: h.amount < 0.095 ? String(format: "%.1f%%", h.amount * 100) : "\(Int((h.amount * 100).rounded()))%", over: over == i)
                    Canvas { ctx, s in
                        let p = s.width / 40, lit = Int((h.amount * 100 / step).rounded())
                        for k in 0..<40 {
                            let on = CGFloat(k) < CGFloat(lit) * min(1, card.reveal * 1.3 - CGFloat(i) * 0.1)
                            ctx.fill(Path(roundedRect: CGRect(x: CGFloat(k) * p, y: 0, width: p * 0.52, height: s.height), cornerRadius: p * 0.26), with: .color(on ? (i == 0 ? .white : Tone.ink) : Tone.ink.opacity(0.15)))
                        }
                    }
                    .frame(height: 10)
                }
                .frame(width: b.width - 26).position(x: b.midX, y: b.midY)
            }
        }
    }
}

// MARK: - Network: does it work, how fast is it, and who is using it?

@available(macOS 26, *)
struct NetworkFace: View {
    let card: Card
    let vitals: Vitals
    let gauges: Gauges
    private static let mid: CGFloat = 189

    static func speed(_ v: Double) -> String {
        v >= 999_500 ? (v >= 99.5e6 ? "\(Int(v / 1e6)) MB/s" : String(format: "%.1f MB/s", v / 1e6)) : "\(Int((v / 1000).rounded())) KB/s"
    }
    private static func link(_ vitals: Vitals) -> String { vitals.signal.map { $0 >= -60 ? L("Strong Wi-Fi") : $0 >= -70 ? L("Fair Wi-Fi") : L("Weak Wi-Fi") } ?? L("By cable") }
    static func answer(_ vitals: Vitals) -> (String, String) {
        let link = link(vitals)
        return switch vitals.reach {
        case .checking: (L("Checking"), link)
        case .online: (L("Online"), (vitals.signal ?? 0) < -70 ? L("Weak Wi-Fi: move closer to the router") : link)
        case .stuck: (L("No internet"), vitals.signal == nil ? L("The cable works; the trouble is beyond it") : L("Wi-Fi works; the trouble is beyond it"))
        case .unplugged: (L("Offline"), L("Not connected to any network"))
        }
    }
    static func meaning(_ m: Double) -> String { m >= 100 ? L("Fast, even for big downloads") : m >= 25 ? L("Good for 4K and video calls") : m >= 8 ? L("Good for calls and HD video") : L("Slow: expect some waiting") }

    var body: some View {
        let answer = Self.answer(vitals), n = Vitals.span, pitch = 236 / CGFloat(n), list = Rows.list(.network, vitals), online = vitals.reach != .unplugged && vitals.reach != .stuck
        let over = card.pointer.flatMap { Rows.at($0, .network) }.flatMap { list.indices.contains($0) ? $0 : nil }
        let line = card.pointer.flatMap { q -> Int? in q.y > 160 && q.y < 214 && q.x > 26 && q.x < 262 ? min(n - 1, Int((q.x - 26) / pitch)) : nil }
        let press = card.pointer.map(Rows.speed.contains) ?? false
        ZStack(alignment: .topLeading) {
            Head(suit: .network)
            if vitals.testing || (vitals.fresh && line == nil), let shown = vitals.testing ? vitals.down * 8 / 1e6 : vitals.speed?.mbps {
                VStack(alignment: .leading, spacing: 0) {
                    Figure(value: shown < 9.95 ? String(format: "%.1f", shown) : "\(Int(shown.rounded()))", unit: "Mbps")
                    Note(text: vitals.testing ? L("Testing your download speed") : Self.meaning(shown)).offset(x: 3, y: -7)
                }
                .offset(x: 25, y: 48)
            } else {
                Answer(word: answer.0, note: line.map { L("%d s ago: %@ down, %@ up", (n - 1 - $0) * Int(Vitals.beat), Self.speed(vitals.downs[$0]), Self.speed(vitals.ups[$0])) } ?? answer.1)
            }
            Canvas { ctx, _ in
                let most = max(30_000, vitals.downs.max() ?? 0, vitals.ups.max() ?? 0)
                var clip = ctx; clip.clip(to: Path(CGRect(x: 24, y: 158, width: 240, height: 58)))
                for i in 0..<n {
                    let t = pop((card.reveal - CGFloat(n - 1 - i) / CGFloat(n) * 0.6) / 0.4)
                    let x = 26 + (CGFloat(i) + 0.5 + gauges.slide) * pitch, w: CGFloat = line == i ? 2.6 : 1.8, faint = 0.42 + 0.58 * CGFloat(i) / CGFloat(n)
                    let a = max(1.8, sqrt(vitals.downs[i] / most) * 24) * t, b = max(1.8, sqrt(vitals.ups[i] / most) * 24) * t
                    clip.fill(Path(roundedRect: CGRect(x: x - w / 2, y: Self.mid - 1.8 - a, width: w, height: a), cornerRadius: w / 2), with: .color(Tone.ink.opacity(line == i ? 1 : faint)))
                    clip.fill(Path(roundedRect: CGRect(x: x - w / 2, y: Self.mid + 1.8, width: w, height: b), cornerRadius: w / 2), with: .color(Tone.ember.opacity(line == i ? 1 : faint + 0.2)))
                }
            }
            if let over { RowGlow(suit: .network, i: over) }
            ForEach(Array(list.enumerated()), id: \.element.id) { i, h in
                let b = Rows.rect(.network, i)
                AppLine(hog: h, amount: Self.speed(h.amount), over: over == i).frame(width: b.width - 24).position(x: b.midX, y: b.midY).opacity(card.reveal)
            }
            if list.isEmpty { Note(text: online ? L("No app is using it right now") : " ").position(x: 144, y: Rows.rect(.network, 0).maxY) }
            HStack(spacing: 7) {
                Image(systemName: "gauge.with.dots.needle.67percent").font(.system(size: 14, weight: .semibold))
                Text(vitals.testing ? L("Testing") : vitals.fresh ? L("Test again") : L("Test my speed")).font(.system(size: 13.5, weight: .semibold)).monospacedDigit()
            }
            .foregroundStyle(Tone.citron)
            .frame(width: Rows.speed.width, height: Rows.speed.height)
            .background(Capsule().fill(Tone.ink.opacity(!online ? 0.35 : press && !vitals.testing ? 0.8 : 1)))
            .scaleEffect(press && !vitals.testing && online ? 1.03 : 1).animation(.spring(duration: 0.25, bounce: 0.4), value: press)
            .position(x: Rows.speed.midX, y: Rows.speed.midY)
        }
    }
}

// MARK: - Access: who can reach into other apps, and has anyone new joined?

/// Where each app stands on the card. The window and the drawing share these places.
@available(macOS 26, *)
@MainActor enum Posts {
    nonisolated static let field = CGRect(x: 22, y: 164, width: 244, height: 118)
    static func shown(_ a: Access) -> [Access.Client] {
        let new = a.fresh
        return Array((new + a.clients.filter { c in !new.contains { $0.id == c.id } }).prefix(18))
    }
    private static func grid(_ n: Int) -> (cols: Int, rows: Int) { let c = n <= 8 ? 4 : n <= 10 ? 5 : 6; return (c, max(1, (n + c - 1) / c)) }
    static func pitch(_ n: Int, in field: CGRect = field) -> CGSize { let g = grid(n); return CGSize(width: field.width / CGFloat(g.cols), height: min(59, field.height / CGFloat(g.rows))) }
    static func center(_ i: Int, _ n: Int, in field: CGRect = field) -> CGPoint {
        let g = grid(n), p = pitch(n, in: field), top = field.midY - p.height * CGFloat(g.rows) / 2
        return CGPoint(x: field.minX + (CGFloat(i % g.cols) + 0.5) * p.width, y: top + (CGFloat(i / g.cols) + 0.5) * p.height)
    }
    static func at(_ q: CGPoint, _ n: Int, in field: CGRect = field) -> Int? { let p = pitch(n, in: field); return (0..<n).first { let c = center($0, n, in: field); return abs(c.x - q.x) < p.width / 2 && abs(c.y - q.y) < p.height / 2 } }
}

@available(macOS 26, *)
struct AccessFace: View {
    let card: Card
    let access: Access

    private static func ago(_ s: Double) -> String { s < 90 ? L("now") : s < 5400 ? L("%d min ago", Int((s / 60).rounded())) : L("%d h ago", Int((s / 3600).rounded())) }
    static func count(_ n: Int) -> String { n == 0 ? L("No app controls your Mac") : n == 1 ? L("1 app can control your Mac") : L("%d apps can control your Mac", n) }
    static func story(_ c: Access.Client) -> String {
        if c.listens { return L("Follows your keyboard and mouse") }
        guard let first = c.reached.first else { return L("Has access, %@", ago(c.last)) }
        return c.reached.count > 1 ? L("Reached %@ +%d, %@", first, c.reached.count - 1, ago(c.last)) : L("Reached %@, %@", first, ago(c.last))
    }

    var body: some View {
        let list = Posts.shown(access), n = list.count, new = access.fresh
        let over = card.pointer.flatMap { Posts.at($0, n) }, press = card.pointer.map(Rows.speed.contains) ?? false
        ZStack(alignment: .topLeading) {
            Head(suit: .access)
            if let over {
                VStack(alignment: .leading, spacing: 4) {
                    Text(list[over].name).font(.system(size: 34, weight: .regular)).tracking(-1.1).lineLimit(1).minimumScaleFactor(0.6)
                    Note(text: Self.story(list[over]))
                }
                .frame(width: 236, height: 98, alignment: .bottomLeading).offset(x: 26, y: 52)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Figure(value: "\(Int((CGFloat(new.isEmpty ? access.clients.count : new.count) * min(1, card.reveal * 1.02)).rounded()))", unit: new.isEmpty ? (access.clients.count == 1 ? L("app") : L("apps")) : (new.count == 1 ? L("new app") : L("new apps")))
                    Note(text: !new.isEmpty ? L("%@ got access", new[0].name) : !access.readable ? L("Unavailable") : access.clients.isEmpty ? L("No app is reaching into others") : L("Can control your Mac")).frame(width: 236, alignment: .leading).offset(x: 3, y: -7)
                }
                .offset(x: 25, y: 48)
            }
            PostsView(access: access, field: Posts.field, reveal: card.reveal, over: over, ink: Tone.ink)
            HStack {
                Text(L("Privacy settings")).font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Image(systemName: "arrow.up.right")
            }
            .foregroundStyle(Tone.blush).padding(.leading, 18).padding(.trailing, 8)
            .frame(width: Rows.speed.width, height: Rows.speed.height)
            .background(Capsule().fill(Tone.ink.opacity(press ? 0.8 : 1)))
            .scaleEffect(press ? 1.03 : 1).animation(.spring(duration: 0.25, bounce: 0.4), value: press)
            .position(x: Rows.speed.midX, y: Rows.speed.midY)
        }
    }
}

/// The apps with access. One dot, one app it reached; a whole ring follows the keyboard and mouse.
@available(macOS 26, *)
struct PostsView: View {
    let access: Access, field: CGRect, reveal: CGFloat, over: Int?, ink: Color
    var body: some View {
        let list = Posts.shown(access), n = list.count, p = Posts.pitch(n, in: field), side = min(p.width, p.height)
        ZStack(alignment: .topLeading) {
            Color.clear
            Canvas { ctx, _ in
                for (i, c) in list.enumerated() {
                    let t = min(1, max(0, (reveal - CGFloat(i) / CGFloat(max(1, n)) * 0.45) / 0.55)), q = Posts.center(i, n, in: field)
                    let r = side * (over == i ? 0.45 : 0.41), ink = access.isNew(c) ? Tone.ember : ink
                    if c.listens || access.isNew(c) {
                        ctx.stroke(Path { $0.addArc(center: q, radius: r, startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * t), clockwise: false) }, with: .color(ink), style: .init(lineWidth: 2.2, lineCap: .round))
                    } else {
                        let k = min(36, max(1, c.reached.count)), d = min(2.8, 2 * .pi * r / CGFloat(k) * 0.62)
                        for j in 0..<k where CGFloat(j) < CGFloat(k) * t {
                            let a = CGFloat(j) / CGFloat(k) * 2 * .pi - .pi / 2
                            ctx.fill(Path(ellipseIn: CGRect(x: q.x + cos(a) * r - d / 2, y: q.y + sin(a) * r - d / 2, width: d, height: d)), with: .color(ink))
                        }
                    }
                }
            }
            ForEach(Array(list.enumerated()), id: \.element.id) { i, c in
                Group {
                    if let p = c.path { Image(nsImage: Pictures.of(p)).resizable().interpolation(.high) }
                    else { Image(systemName: "gearshape.fill").resizable().scaledToFit().padding(3) }
                }
                .frame(width: side * 0.52, height: side * 0.52)
                .scaleEffect(max(0.001, pop((reveal - CGFloat(i) / CGFloat(max(1, n)) * 0.45) / 0.4)) * (over == i ? 1.12 : 1))
                .animation(.spring(duration: 0.25, bounce: 0.4), value: over == i)
                .position(Posts.center(i, n, in: field))
            }
        }
    }
}
