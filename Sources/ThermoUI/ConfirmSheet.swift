import SwiftUI
import ThermoL10n

/// ImageRenderer cannot draw AppKit-backed scroll views.
package var renderingPreview=false

/// The same confirmation layout for actions that are not an AgentDoctor `Action` (e.g. disk cleanup):
/// a title, a summary, the exact lines that will run, and a note on how it can be undone.
package struct ConfirmSheet: View {
    let title: String
    let summary: String
    let destructive: Bool
    let heading: String
    let lines: [String]
    var retainedLines: [String] = []
    var detailLines: [String] = []
    let footnote: String
    let confirmTitle: String
    var confirmEnabled = true
    /// An optional control shown above the footnote, such as a removal option.
    var accessory: AnyView? = nil
    let confirm: () -> Void
    let cancel: () -> Void
    @State private var query = ""


    package init(title:String,summary:String,destructive:Bool,heading:String,lines:[String],retainedLines:[String] = [],detailLines:[String] = [],footnote:String,confirmTitle:String,confirmEnabled:Bool = true,accessory:AnyView? = nil,confirm:@escaping ()->Void,cancel:@escaping ()->Void) {
        self.title=title;self.summary=summary;self.destructive=destructive;self.heading=heading;self.lines=lines
        self.retainedLines=retainedLines;self.detailLines=detailLines;self.footnote=footnote;self.confirmTitle=confirmTitle
        self.confirmEnabled=confirmEnabled;self.accessory=accessory;self.confirm=confirm;self.cancel=cancel
    }

    func list(_ values: [String]) -> some View {
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(Array(values.enumerated()), id: \.offset) { _, l in
                Text(l).font(Theme.mono).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSearch: Bool { lines.count + retainedLines.count + detailLines.count > 8 }
    private var inspectingMatches: Bool { canSearch && !term.isEmpty }

    private func shown(_ rows: [String]) -> [String] {
        inspectingMatches ? rows.filter { $0.localizedCaseInsensitiveContains(term) } : rows
    }

    private var reviewContent: some View {
        let actions = shown(lines), kept = shown(retainedLines), details = shown(detailLines)
        return VStack(alignment: .leading, spacing: 10) {
            if !actions.isEmpty || !inspectingMatches {
                Text(heading).font(Theme.sectionTitle)
                if actions.isEmpty { Text(tr("No items selected")).font(Theme.caption).foregroundStyle(Theme.textSecondary) }
                else { list(actions) }
            }
            if !kept.isEmpty {
                Text(tr("Kept in place")).font(Theme.sectionTitle)
                list(kept)
            }
            if !details.isEmpty {
                Text(tr("Details")).font(Theme.sectionTitle)
                list(details)
            }
            if inspectingMatches && actions.isEmpty && kept.isEmpty && details.isEmpty {
                Text(tr("No matching items")).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: destructive ? "exclamationmark.triangle.fill" : "doc.text.magnifyingglass")
                    .font(Theme.heading).foregroundStyle(destructive ? Color.orange : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.heading).accessibilityAddTraits(.isHeader)
                    Text(summary).font(Theme.secondary).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if canSearch {
                SearchField(text: $query, prompt: tr("Find an item in this review"))
                    .accessibilityIdentifier("confirmation-find-item")
            }
            // ImageRenderer cannot draw scroll views; previews get the plain list.
            if renderingPreview {
                reviewContent
            } else {
                if shown(lines).count + shown(retainedLines).count + shown(detailLines).count > 8 {
                    ScrollView { reviewContent }.frame(height: 220)
                } else {
                    // Size the sheet on its first layout pass; macOS need not resize an already presented window.
                    ReviewViewport {
                        reviewContent.fixedSize(horizontal: false, vertical: true).hidden().accessibilityHidden(true)
                        ScrollView { reviewContent }
                    }
                }
            }
            if inspectingMatches {
                HStack {
                    Text(tr("Clear the search to confirm the full selection."))
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button(tr("Show full selection")) { query = "" }
                        .buttonStyle(PillButtonStyle(.inline)).controlSize(.small)
                }
            }
            if let accessory { accessory }
            Text(footnote).font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: Theme.Space.s) {
                Spacer()
                Button(tr("Cancel"), action: cancel).keyboardShortcut(.cancelAction)
                    .buttonStyle(PillButtonStyle(.secondary))
                Button(role: destructive ? .destructive : nil, action: confirm) { Text(confirmTitle) }
                    .disabled(!confirmEnabled || inspectingMatches)
                    .keyboardShortcut(.defaultAction).buttonStyle(PillButtonStyle(.primary))
            }
        }
        .padding(20)
        .frame(width: 480)
        // Set the presentation's native appearance too: a dark SwiftUI environment alone
        // can leave the sheet background light while its labels and Cancel button are white.
        .preferredColorScheme(.dark)
    }
}


private struct ReviewViewport: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let content = subviews[0].sizeThatFits(.init(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? content.width, height: min(220, content.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let origin = CGPoint(x: bounds.minX, y: bounds.minY)
        subviews[0].place(at: origin, anchor: .topLeading, proposal: .init(width: bounds.width, height: nil))
        subviews[1].place(at: origin, anchor: .topLeading, proposal: .init(bounds.size))
    }
}
