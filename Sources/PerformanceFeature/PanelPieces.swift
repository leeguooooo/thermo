import ThermoUI
import SwiftUI

struct PanelCard<Content: View>: View {
    let title: String
    let symbol: String
    var tint: Color = Theme.textTertiary
    var badge: String? = nil
    var badgeTint: Color = Theme.textSecondary
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(tint).accessibilityHidden(true)
                // One line each: in English "Free space · 995 GB total" is a hair too wide for a half-width card.
                Text(title).font(Theme.label).foregroundStyle(Theme.textTertiary).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                if let badge {
                    Text(badge).font(Theme.label.monospacedDigit()).foregroundStyle(badgeTint)
                        .lineLimit(1).minimumScaleFactor(0.85)
                        .contentTransition(.numericText())
                }
            }
            content()
        }
        .padding(Theme.Space.m - 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.radius - 1, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius - 1, style: .continuous).strokeBorder(Theme.hairline))
    }
}

struct BigValue: View {
    let value: String
    var unit: String? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(value).font(Theme.figure(.metric)).foregroundStyle(Theme.textPrimary)
                .lineLimit(1).minimumScaleFactor(0.7)
                .contentTransition(.numericText())
            if let unit, value != "—" { Text(unit).font(Theme.label).foregroundStyle(Theme.textTertiary) }
        }
    }
}

/// Missing samples leave gaps; isolated readings remain visible as dots.
struct Sparkline: View {
    let values: [Double?]
    var top: Double? = nil
    var color: Color = Theme.accent

    static func runs(_ values: [Double?]) -> [[CGPoint]] {
        var runs = [[CGPoint]]()
        var current = [CGPoint]()
        for (index, value) in values.enumerated() {
            if let value, value.isFinite, value >= 0 {
                current.append(CGPoint(x: CGFloat(index), y: CGFloat(value)))
            } else if !current.isEmpty {
                runs.append(current)
                current = []
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    var body: some View {
        Canvas { context, size in
            let runs = Self.runs(values)
            let peak = max(CGFloat(top ?? 0), runs.lazy.flatMap { $0 }.map(\.y).max() ?? 0, 1e-9)
            let offset = CGFloat(PanelModel.length - values.count)
            for run in runs {
                let points = run.map { point in
                    CGPoint(x: (point.x + offset) * (size.width - 3) / CGFloat(PanelModel.length - 1) + 1.5,
                            y: (1 - point.y / peak) * (size.height - 3) + 1.5)
                }
                guard let first = points.first, let last = points.last else { continue }
                if points.count == 1 {
                    context.fill(Path(ellipseIn: CGRect(x: first.x - 1.5, y: first.y - 1.5, width: 3, height: 3)), with: .color(color))
                } else {
                    var line = Path()
                    line.addLines(points)
                    var fill = line
                    fill.addLine(to: CGPoint(x: last.x, y: size.height))
                    fill.addLine(to: CGPoint(x: first.x, y: size.height))
                    fill.closeSubpath()
                    context.fill(fill, with: .linearGradient(Gradient(colors: [color.opacity(0.28), color.opacity(0.02)]),
                                                             startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                    context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
                }
            }
        }
        .frame(height: 26)
        .accessibilityHidden(true)
    }
}

struct UsageBar: View {
    let fraction: Double
    var color: Color = Theme.accent
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.07))
                Capsule().fill(color).frame(width: g.size.width * CGFloat(min(1, max(0, fraction.isFinite ? fraction : 0))))
            }
        }
        .frame(height: 4).padding(.vertical, 11)
        .accessibilityHidden(true)
    }
}

/// A plain-SwiftUI button: it also draws in the `--render-preview` image, unlike AppKit controls.
