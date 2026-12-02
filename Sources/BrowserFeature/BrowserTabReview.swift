import CleanKit
import SwiftUI
import ThermoL10n
import ThermoUI

/// Keep the reviewed tab identities and their order fixed, even if the browser changes under the sheet.
struct BrowserTabReviewSelection {
    let tabs: [ChromeInspector.Tab]
    var included: Set<String>
    init(_ tabs: [ChromeInspector.Tab]) {
        self.tabs = tabs
        included = Set(tabs.map(\.selectionID))
    }
    var chosen: [ChromeInspector.Tab] { tabs.filter { included.contains($0.selectionID) } }
    func matching(_ query: String) -> [ChromeInspector.Tab] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? tabs : tabs.filter { ($0.title + " " + $0.url).localizedCaseInsensitiveContains(term) }
    }
}

struct BrowserTabReview: View {
    let title: String
    let summary: String
    let footnote: String
    let confirmTitle: String
    let position: (ChromeInspector.Tab) -> String?
    let cancel: () -> Void
    let confirm: ([ChromeInspector.Tab], String?) -> Void
    @State private var selection: BrowserTabReviewSelection
    @State private var query = ""
    @State private var name: String
    private let namesBatch: Bool

    init(tabs: [ChromeInspector.Tab], name: String? = nil, title: String, summary: String, footnote: String,
         confirmTitle: String, position: @escaping (ChromeInspector.Tab) -> String?,
         cancel: @escaping () -> Void, confirm: @escaping ([ChromeInspector.Tab], String?) -> Void) {
        self.title = title; self.summary = summary; self.footnote = footnote; self.confirmTitle = confirmTitle
        self.position = position; self.cancel = cancel; self.confirm = confirm
        namesBatch = name != nil
        _name = State(initialValue: name ?? "")
        _selection = State(initialValue: BrowserTabReviewSelection(tabs))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text(title).font(Theme.heading).accessibilityAddTraits(.isHeader)
            Text(summary).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if namesBatch {
                TextField(tr("Name this saved set (optional)"), text: $name).textFieldStyle(.roundedBorder)
            }
            HStack {
                SearchField(text: $query, prompt: tr("Search pages"))
                Text(trCount(selection.chosen.count, "%1$@ page selected", "%1$@ pages selected"))
                    .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
            }
            let matching = selection.matching(query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if matching.isEmpty { Text(tr("No matching pages.")).padding(Theme.Space.m) }
                    ForEach(matching, id: \.selectionID) { tab in
                        Toggle(isOn: Binding(get: { selection.included.contains(tab.selectionID) }, set: { on in
                            if on { selection.included.insert(tab.selectionID) } else { selection.included.remove(tab.selectionID) }
                        })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tab.title.isEmpty ? tab.url : tab.title).font(Theme.rowTitle)
                                if let location = position(tab) { Text(location).font(Theme.caption).foregroundStyle(Theme.textSecondary) }
                                Text(tab.url).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                                    .lineLimit(2).truncationMode(.middle).help(tab.url)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.checkbox).padding(Theme.Space.s)
                        Divider()
                    }
                }
            }.frame(height: min(230, max(80, CGFloat(selection.tabs.count) * 60))).glass()
            Text(footnote).font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(tr("Cancel"), action: cancel).buttonStyle(PillButtonStyle()).keyboardShortcut(.cancelAction)
                Button(confirmTitle) { confirm(selection.chosen, namesBatch ? name : nil) }
                    .buttonStyle(PillButtonStyle(prominent: true)).disabled(selection.included.isEmpty)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: min(560, (NSScreen.main?.visibleFrame.width ?? 640) - 50))
    }
}
