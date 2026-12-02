import SwiftUI

/// A panel: what cards and rows sit on. One flat surface with a hairline; no shadow.
package struct GlassPanel: ViewModifier {
    package init(radius:CGFloat = Theme.radius,highlighted:Bool = false) {self.radius=radius;self.highlighted=highlighted}
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat = Theme.radius
    var highlighted = false

    private var panelFill: Color {
        if reduceTransparency || contrast == .increased {
            return highlighted ? Color(red: 0.14, green: 0.15, blue: 0.17) : Color(red: 0.11, green: 0.12, blue: 0.14)
        }
        return highlighted ? Theme.surfaceRaised : Theme.surface
    }

    package func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(panelFill))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(contrast == .increased ? Color.white.opacity(0.6) : highlighted ? Theme.border.opacity(1.6) : Theme.hairline,
                              lineWidth: contrast == .increased ? 2 : 1))
    }
}

extension View {
    package func glass(radius: CGFloat = Theme.radius, highlighted: Bool = false) -> some View {
        modifier(GlassPanel(radius: radius, highlighted: highlighted))
    }
}

/// Filled commands, secondary actions and lightweight links share the same sizing and feedback.
package struct PillButtonStyle: ButtonStyle {
    package enum Emphasis { case primary, secondary, inline }

    private let emphasis: Emphasis
    private let color: Color
    @Environment(\.controlSize) private var controlSize

    package init(prominent: Bool = false, color: Color = Theme.accent) {
        self.init(prominent ? .primary : .secondary, color: color)
    }

    package init(_ emphasis: Emphasis, color: Color = Theme.accent) {
        self.emphasis = emphasis
        self.color = color
    }

    package func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, emphasis: emphasis,
             tint: configuration.role == .destructive ? Theme.danger : color,
             compact: controlSize == .small || controlSize == .mini, large: controlSize == .large)
    }

    private struct Face: View {
        let configuration: Configuration
        let emphasis: Emphasis
        let tint: Color
        let compact: Bool
        let large: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.isFocused) private var focused
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.displayScale) private var displayScale
        @State private var hovered = false

        private var pressed: Bool { enabled && configuration.isPressed }
        private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: compact ? 6 : 8, style: .continuous) }

        private var ink: Color {
            guard enabled else { return .secondary }
            switch emphasis {
            case .primary: return .white
            case .secondary: return .primary
            case .inline: return tint
            }
        }

        private var backgroundColor: Color {
            guard enabled else { return emphasis == .inline ? .clear : .primary.opacity(0.045) }
            switch emphasis {
            case .primary: return tint
            case .secondary: return .primary.opacity(pressed ? 0.15 : hovered ? 0.105 : 0.055)
            case .inline: return tint.opacity(pressed ? 0.18 : hovered ? 0.10 : 0)
            }
        }

        var body: some View {
            configuration.label
                .font(.system(size: large ? 14 : compact ? 12 : 13, weight: emphasis == .primary ? .semibold : .medium))
                .foregroundStyle(ink)
                .lineLimit(1)
                .padding(.horizontal, emphasis == .inline ? 6 : large ? 19 : compact ? 10 : 13)
                .frame(minHeight: large ? 38 : compact ? 24 : 30)
                .background {
                    shape.fill(backgroundColor)
                    if emphasis == .primary && enabled {
                        // Deepen the existing tint behind small white labels.
                        shape.fill(.black.opacity(pressed ? 0.39 : hovered ? 0.31 : 0.27))
                    }
                }
                .overlay {
                    if focused && enabled {
                        shape.strokeBorder(tint, lineWidth: 2)
                    } else if emphasis != .inline {
                        shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.58 : hovered && enabled ? 0.23 : 0.12),
                                          lineWidth: contrast == .increased ? 1.5 : 1 / max(1, displayScale))
                    }
                }
                .contentShape(shape)
                .onHover { hovered = $0 }
                .animation(reduceMotion ? nil : Theme.quick, value: hovered)
                .animation(reduceMotion ? nil : Theme.quick, value: pressed)
        }
    }
}
