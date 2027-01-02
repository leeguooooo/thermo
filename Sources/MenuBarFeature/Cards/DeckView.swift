// Adapted from Khizarshah01/cloche (MIT), d553ed9. See Cloche-LICENSE.txt.
import SwiftUI

@available(macOS 26, *)
struct DeckView: View {
    let deck: Deck
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if deck.style == .pane { PaneView(deck: deck) } else {
                ForEach(deck.cards) { CardView(card: $0, deck: deck) }
                Tabs(deck: deck).zIndex(100)
            }
        }
    }
}

@available(macOS 26, *)
struct Sheet: View {
    let suit: Suit
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Deck.corner, style: .continuous)
        ZStack {
            shape.fill(.black.opacity(0.34)).blur(radius: 22).offset(y: 18).padding(10)
            shape.fill(.black.opacity(0.22)).blur(radius: 3).offset(y: 2)
            shape.fill(Tone.fill(suit))
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.06), .white.opacity(0.18)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8)
        }
    }
}

@available(macOS 26, *)
private struct CardView: View {
    let card: Card
    let deck: Deck
    var body: some View {
        Face(card: card, deck: deck)
            .background { Sheet(suit: card.suit) }
            .overlay { Sheen(card: card) }
            .rotation3DEffect(.degrees(card.tilt.width), axis: (0, 1, 0), perspective: 0.45)
            .rotation3DEffect(.degrees(card.tilt.height), axis: (1, 0, 0), perspective: 0.45)
            .scaleEffect(card.scale)
            .rotationEffect(.degrees(card.angle))
            .position(card.pos)
            .zIndex(card.z)
            .opacity(min(1, max(0, (card.scale - 0.05) * 12)))
            .accessibilityElement(children: card.suit == .icons ? .contain : .ignore)
            .accessibilityLabel(card.suit.name)
    }
}

/// Light that slides over the card as it leans.
@available(macOS 26, *)
private struct Sheen: View {
    let card: Card
    var body: some View {
        let on = min(1, (abs(card.tilt.width) + abs(card.tilt.height)) / 5)
        RoundedRectangle(cornerRadius: Deck.corner, style: .continuous)
            .fill(RadialGradient(colors: [.white.opacity(card.suit == .icons ? 0 : 0.2), .clear], center: UnitPoint(x: 0.5 + card.tilt.width / 13, y: 0.5 - card.tilt.height / 10), startRadius: 0, endRadius: 210))
            .opacity(on).allowsHitTesting(false)
    }
}

/// The small cards and the button that lays them all out.
@available(macOS 26, *)
private struct Tabs: View {
    let deck: Deck
    var body: some View {
        let on = deck.appear, front = deck.front.rawValue
        ZStack(alignment: .topLeading) {
            Color.clear
            Color.clear.frame(width: Deck.tabPitch * CGFloat(Suit.count + 1) + 14, height: 52).glassEffect(.regular.tint(.black.opacity(0.5)), in: .capsule)
                .position(x: deck.stage, y: deck.tabsY)
            ForEach(0...Suit.count, id: \.self) { i in
                let chosen = i == Suit.count ? deck.isSpread : !deck.isSpread && i == front
                Group {
                    if i < Suit.count { Mini(suit: Suit(rawValue: i)!, deck: deck) }
                    else { Image(systemName: "rectangle.portrait.on.rectangle.portrait.angled").font(.system(size: 16, weight: .medium)).foregroundStyle(.white) }
                }
                .frame(width: 24, height: 30)
                .scaleEffect(chosen ? 1.22 : deck.hoverTab == i ? 1.12 : 1)
                .offset(y: chosen ? -1.5 : 0)
                .animation(.spring(duration: 0.35, bounce: 0.45), value: chosen)
                .animation(.spring(duration: 0.25, bounce: 0.4), value: deck.hoverTab)
                .position(x: deck.tabX(i), y: deck.tabsY)
                .accessibilityElement().accessibilityLabel(i < Suit.count ? Suit(rawValue: i)!.name : L("Lay out all cards")).accessibilityAddTraits(.isButton)
            }
            if let text = deck.hoverTab.map({ $0 < Suit.count ? Suit(rawValue: $0)!.name : deck.isSpread ? L("Stack them") : L("Lay them all out") }) ?? deck.hint {
                Text(text).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white).lineLimit(1).fixedSize()
                    .padding(.horizontal, 12).padding(.vertical, 6).glassEffect(.regular.tint(.black.opacity(0.5)), in: .capsule)
                    .position(x: deck.hoverTab.map { deck.tabX($0) } ?? deck.stage, y: deck.tabsY + 46)
            }
        }
        .opacity(on).offset(y: (1 - on) * -14)
    }
}

/// A card at the size of a fingernail, still showing its reading.
@available(macOS 26, *)
private struct Mini: View {
    let suit: Suit
    let deck: Deck
    var body: some View {
        let v = deck.vitals
        Canvas { ctx, s in
            let ink = Tone.text(suit)
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: s), cornerRadius: 7, style: .continuous), with: .color(Tone.fill(suit)))
            switch suit {
            case .icons:
                for i in 0..<4 { ctx.fill(Path(roundedRect: CGRect(x: 5.5 + CGFloat(i % 2) * 7.5, y: 8.5 + CGFloat(i / 2) * 7.5, width: 5.5, height: 5.5), cornerRadius: 1.7), with: .color(ink)) }
            case .storage:
                let used = v.diskTotal > 0 ? 1 - v.diskFree / v.diskTotal : 0
                for i in 0..<12 { let r = 3 - i / 3, c = i % 3
                    ctx.fill(Path(ellipseIn: CGRect(x: 5.2 + CGFloat(c) * 5.2, y: 5.4 + CGFloat(r) * 5.2, width: 3.4, height: 3.4)), with: .color(Double(i) + 0.5 < used * 12 ? .white.opacity(0.6) : Tone.ember)) }
            case .memory:
                let c = CGPoint(x: s.width / 2, y: s.height / 2), used = v.memory.total > 0 ? v.memory.used / v.memory.total : 0
                ctx.stroke(Path { $0.addArc(center: c, radius: 6.6, startAngle: .zero, endAngle: .degrees(360), clockwise: false) }, with: .color(ink.opacity(0.18)), lineWidth: 3.2)
                ctx.stroke(Path { $0.addArc(center: c, radius: 6.6, startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * used), clockwise: false) }, with: .color(ink), lineWidth: 3.2)
            case .cpu:
                let g = deck.gauges.cores, n = max(1, g.count)
                for i in 0..<3 { let part = g.isEmpty ? 0 : g[(i * n / 3)..<max(i * n / 3 + 1, (i + 1) * n / 3)].max() ?? 0, h = 3.4 + 14 * part
                    ctx.fill(Path(roundedRect: CGRect(x: 5 + CGFloat(i) * 5.2, y: 24 - h, width: 3.6, height: h), cornerRadius: 1.6), with: .color(ink)) }
            case .network:
                let most = max(30_000, v.downs.suffix(6).max() ?? 0)
                for i in 0..<6 { let h = 2.5 + 9 * sqrt(min(1, v.downs[Vitals.span - 6 + i] / most))
                    ctx.fill(Path(roundedRect: CGRect(x: 4.6 + CGFloat(i) * 2.6, y: 15 - h, width: 1.6, height: h * 1.7), cornerRadius: 0.8), with: .color(ink)) }
            case .access:
                let c = CGPoint(x: s.width / 2, y: s.height / 2), alarm = !deck.access.fresh.isEmpty
                for i in 0..<9 { let a = CGFloat(i) / 9 * 2 * .pi - .pi / 2; ctx.fill(Path(ellipseIn: CGRect(x: c.x + cos(a) * 7.4 - 1.2, y: c.y + sin(a) * 7.4 - 1.2, width: 2.4, height: 2.4)), with: .color(ink)) }
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - 3.4, y: c.y - 3.4, width: 6.8, height: 6.8)), with: .color(alarm ? Tone.ember : ink))
            }
        }
    }
}
