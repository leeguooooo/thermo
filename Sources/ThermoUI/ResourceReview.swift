import SwiftUI
import ThermoL10n

/// A comparison stays local to the page. It cannot initiate an operation or imply
/// that a change between samples was caused by the user's last action.
package struct ResourceReview: View {
    package struct Metric {
        let title: String
        let value: String
        package init(_ title: String, _ value: String) {
            self.title = title
            self.value = value
        }
    }
    private let symbol: String
    private let tone: Color
    private let title: String
    private let detail: String
    private let metrics: [Metric]
    private let sampled: Date
    private let mark: Date?
    private let compare: () -> Void
    private let previous: [String]

    package init(_ symbol: String, tone: Color, title: String, detail: String, metrics: [Metric],
                 sampled: Date, mark: Date?, previous: [String], compare: @escaping () -> Void) {
        self.symbol = symbol
        self.tone = tone
        self.title = title
        self.detail = detail
        self.metrics = metrics
        self.sampled = sampled
        self.mark = mark
        self.previous = previous
        self.compare = compare
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(tone).font(.system(size: 18, weight: .medium))
                Text(title).font(Theme.heading).foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: compare) {
                    Label(mark == nil ? tr("Start comparison") : tr("End comparison"),
                          systemImage: mark == nil ? "arrow.left.arrow.right" : "xmark")
                }.buttonStyle(PillButtonStyle()).controlSize(.small)
                    .help(tr("Keep the current values alongside each new reading while you make changes."))
            }
            HStack(spacing: 0) {
                ForEach(metrics.indices, id: \.self) { i in
                    if i > 0 { Rectangle().fill(Theme.border).frame(width: 1).padding(.horizontal, 14) }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(metrics[i].title).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                        Text(metrics[i].value).font(Theme.figure(.metric))
                            .foregroundStyle(i == 0 ? tone : Theme.textPrimary)
                            .lineLimit(1).minimumScaleFactor(0.6)
                        if mark != nil && previous.indices.contains(i) {
                            Text(tr("Before  %1$@", previous[i])).font(Theme.caption.monospacedDigit())
                                .foregroundStyle(Theme.textSecondary).lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }.fixedSize(horizontal: false, vertical: true)
            if let mark {
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                    Text(mark, style: .time)
                    if sampled > mark {
                        Image(systemName: "arrow.right")
                        Text(sampled, style: .time)
                        Text(tr("Live comparison"))
                    } else { Text(tr("Waiting for the next reading…")) }
                }.font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
            }
            if !detail.isEmpty {
                Divider()
                // Keep the live label in sync with VoiceOver even when an earlier
                // reading was selected. Do not retain a selectable text view across samples.
                Text(detail).font(Theme.body).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .id(detail)
            }
        }
        .padding(18)
        .background(LinearGradient(colors: [tone.opacity(0.11), Theme.surface],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).stroke(tone.opacity(0.22)))
    }
}
