import AppKit
import SwiftUI
import ThermoL10n
import ThermoUI

struct QuickNavigator: View {
    @ObservedObject var center: ModuleCenter
    let open: (WorkspaceDestination) -> Void

    var body: some View {
        NavigatorSheet(catalog: WorkspaceDestination.catalog(center), open: open)
    }
}

private struct NavigatorSheet: View {
    let catalog: [WorkspaceDestination]
    let open: (WorkspaceDestination) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage(WorkspaceShortlist.pinsKey) private var pinned = ""
    @AppStorage(WorkspaceShortlist.recentsKey) private var recent = ""
    @State private var query = ""
    @State private var selection: String?
    @State private var hovered: String?

    private struct Section: Identifiable {
        let title: String
        var items: [WorkspaceDestination]
        var id: String { title }
    }

    private func sections(_ catalog: [WorkspaceDestination]) -> [Section] {
        if !FeatureCatalogSearch.terms(query).isEmpty {
            return [.init(title: tr("Results"), items: WorkspaceDestination.matches(catalog, query: query))]
        }
        let available = catalog.filter { !$0.isDisabledFeature }
        let byID = Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pins = WorkspaceShortlist.ids(pinned)
        let recents = WorkspaceShortlist.ids(recent).filter { !pins.contains($0) }
        let used = Set(pins + recents)
        return [.init(title: tr("Pinned"), items: pins.compactMap { byID[$0] }),
                .init(title: tr("Recently opened"), items: recents.compactMap { byID[$0] }),
                .init(title: tr("Pages and tools"), items: available.filter { !used.contains($0.id) })]
            .filter { !$0.items.isEmpty }
    }

    var body: some View {
        let groups = sections(catalog)
        let results = groups.flatMap(\.items)
        let current = results.first { $0.id == selection } ?? results.first
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.accent)
                NavigatorInput(query: Binding(get: { query }, set: { selection = nil; query = $0 }), move: { offset in move(offset, in: results, current: current) },
                               choose: { if let current { open(current) } }, close: { dismiss() })
                    .frame(height: 29)
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").glyphTarget() }
                    .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).help(tr("Close")).accessibilityLabel(tr("Close"))
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            if results.isEmpty {
                EmptyState(symbol: "magnifyingglass", title: tr("No matching items"))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(groups) { group in
                                Text(group.title).font(Theme.label).foregroundStyle(Theme.textTertiary)
                                    .padding(.leading, 10).padding(.top, 8).padding(.bottom, 3)
                                ForEach(group.items) { item in
                                    row(item, selected: item.id == current?.id)
                                        .id(item.id)
                                }
                            }
                        }.padding(.horizontal, 8).padding(.vertical, 5)
                    }
                    .onChange(of: current?.id) { id in
                        if let id { reader.scrollTo(id) }
                    }
                    .onChange(of: query) { _ in
                        if let id = results.first?.id { reader.scrollTo(id, anchor: .top) }
                    }
                }
            }
            Divider()
            HStack(spacing: 12) {
                if let current, !current.isDisabledFeature {
                    let hasPin = WorkspaceShortlist.ids(pinned).contains(current.id)
                    Button {
                        selection = current.id
                        pinned = WorkspaceShortlist.toggling(current.id, in: pinned)
                    } label: {
                        Label(hasPin ? tr("Unpin from sidebar") : tr("Pin to sidebar"), systemImage: hasPin ? "pin.slash" : "pin")
                    }.buttonStyle(PillButtonStyle(.inline)).controlSize(.small)
                    .accessibilityIdentifier("navigator-pin")
                }
                Spacer()
                Text(tr("↑ ↓ Select")).accessibilityHidden(true)
                Button { if let current { open(current) } } label: {
                    HStack(spacing: 5) { Text(tr("Open")); Image(systemName: "return") }
                }
                .buttonStyle(PillButtonStyle(.primary)).controlSize(.small).disabled(current == nil)
                .accessibilityIdentifier("navigator-open")
            }
            .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .frame(width: 500, height: 398).background(Theme.canvas)
        .accessibilityIdentifier("workspace-navigator")
    }

    private func row(_ item: WorkspaceDestination, selected: Bool) -> some View {
        Button { open(item) } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol).foregroundStyle(selected ? Theme.accent : Theme.textSecondary).frame(width: 20)
                Text(item.title).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Spacer(minLength: 6)
                if WorkspaceShortlist.ids(pinned).contains(item.id) {
                    Image(systemName: "pin.fill").font(Theme.caption).foregroundStyle(Theme.accent)
                }
                Text(item.detail).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .padding(.horizontal, 10).frame(minHeight: 35)
            .background(selected ? Theme.accent.opacity(0.16) : hovered == item.id ? Theme.surface : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? item.id : (hovered == item.id ? nil : hovered) }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("navigator-result-" + item.id)
    }

    private func move(_ offset: Int, in items: [WorkspaceDestination], current: WorkspaceDestination?) {
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.id == current?.id } ?? 0
        selection = items[min(items.count - 1, max(0, index + offset))].id
    }
}

private struct NavigatorInput: NSViewRepresentable {
    @Binding var query: String
    let move: (Int) -> Void
    let choose: () -> Void
    let close: () -> Void

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 18, weight: .medium)
        field.placeholderString = tr("Find a page or tool")
        field.setAccessibilityLabel(tr("Find a page or tool"))
        field.setAccessibilityIdentifier("navigator-search")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.input = self
        if field.stringValue != query, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = query
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var input: NavigatorInput
        init(_ input: NavigatorInput) { self.input = input }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { input.query = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveDown(_:)): input.move(1)
            case #selector(NSResponder.moveUp(_:)): input.move(-1)
            case #selector(NSResponder.insertNewline(_:)): input.choose()
            case #selector(NSResponder.cancelOperation(_:)): input.close()
            default: return false
            }
            return true
        }
    }
}
