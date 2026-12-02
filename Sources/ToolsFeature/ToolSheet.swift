import AppKit
import SwiftUI
import ThermoUI
import ThermoL10n

/// Compact settings window with a fixed title and actions, even when translated instructions need to scroll.
struct ToolSheet<Content: View, Actions: View>: View {
    let title: String
    let symbol: String
    let summary: String
    var width: CGFloat = 520
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions

    private var settings: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.xl)
            .padding(.vertical, Theme.Space.l)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: Theme.Space.m) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 34, height: 34)
                    .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text(summary).font(Theme.body).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.xl)
            .padding(.top, Theme.Space.xl)
            .padding(.bottom, Theme.Space.m)

            ViewThatFits(in: .vertical) {
                settings.fixedSize(horizontal: false, vertical: true)
                ScrollView { settings }
            }

            Divider()
            HStack(spacing: Theme.Space.s, content: actions)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, Theme.Space.xl)
                .padding(.vertical, Theme.Space.m)
                .background(Theme.surface)
        }
        .frame(width: min(width, (NSScreen.main?.visibleFrame.width ?? width + 48) - 48))
        .frame(maxHeight: max(300, (NSScreen.main?.visibleFrame.height ?? 850) - 90))
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.canvas)
    }
}

struct ToolGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s, content: content)
            .padding(Theme.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    }
}

struct ToolActionRow<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.s, content: content).fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: Theme.Space.s, content: content)
        }
    }
}


struct ToolRefreshButton: View {
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(tr("Refresh"), systemImage: "arrow.clockwise")
                .frame(minHeight: 28)
        }
        .buttonStyle(.borderless)
        .disabled(busy)
    }
}
