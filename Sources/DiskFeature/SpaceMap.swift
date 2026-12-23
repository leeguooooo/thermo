import CleanKit
import SwiftUI
import ThermoL10n
import ThermoUI

/// Split near half the measured bytes along the longer axis. Tiny locations
/// remain reachable in the list even if their tiles cannot carry labels.
struct SpaceMap: View {
    let entries: [SpaceOverview.Entry]
    let open: (SpaceOverview.Entry) -> Void
    @State private var hover: String?

    static func frames(_ sizes: ArraySlice<Double>, in area: CGRect) -> [CGRect] {
        guard sizes.count > 1 else { return sizes.isEmpty ? [] : [area] }
        let total = sizes.reduce(0, +)
        guard total > 0 else { return [] }
        var sum = 0.0
        var cut = sizes.startIndex
        for index in sizes.indices.dropLast() {
            sum += sizes[index]
            cut = index + 1
            if sum >= total / 2 || sum + sizes[cut] / 2 >= total / 2 { break }
        }
        let horizontal = area.width >= area.height
        let distance = (horizontal ? area.width : area.height) * CGFloat(sum / total)
        let (a, b) = area.divided(atDistance: distance, from: horizontal ? .minXEdge : .minYEdge)
        return frames(sizes[..<cut], in: a) + frames(sizes[cut...], in: b)
    }

    var body: some View {
        let items = Array(entries.filter { $0.bytes > 0 && $0.id != "other" }.sorted {
            $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
        }.prefix(12))
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(tr("Largest measured locations · select a tile for details"))
                    .font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                GeometryReader { geo in
                    let frames = Self.frames(items.map { Double($0.bytes) }[...], in: CGRect(origin: .zero, size: geo.size))
                    ZStack(alignment: .topLeading) {
                        ForEach(Array(zip(items, frames)), id: \.0.id) { item, area in
                            tile(item, area: area).position(x: area.midX, y: area.midY)
                        }
                    }.frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                }.frame(height: 218)
            }
        }
    }

    func tile(_ entry: SpaceOverview.Entry, area: CGRect) -> some View {
        let style = SpaceStyle.of(entry.id)
        let title = style.title ?? entry.title
        let focused = hover == entry.id
        return Button { open(entry) } label: {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 7).fill(style.color.opacity(focused ? 0.56 : 0.28))
                if area.width >= 68 && area.height >= 34 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(Theme.rowTitle).lineLimit(1)
                        if area.height >= 58 {
                            Text(entry.sizeText).font(Theme.figure(.large)).lineLimit(1).minimumScaleFactor(0.65)
                        }
                    }.padding(8)
                }
            }
            .frame(width: max(0, area.width - 3), height: max(0, area.height - 3))
            .clipped().contentShape(Rectangle())
        }.buttonStyle(.plain).help(title + "  " + entry.sizeText)
            .accessibilityLabel(title + "  " + entry.sizeText)
            .onHover { inside in if inside { hover = entry.id } else if focused { hover = nil } }
    }
}
