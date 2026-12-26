import AppKit
import SwiftUI
import ThermoL10n
import ThermoUI

@MainActor final class WebExportHistory: ObservableObject {
    enum State {
        case writing(Progress), stopping, saved, cancelled, failed(String)
        var active: Bool {
            switch self { case .writing, .stopping: return true; default: return false }
        }
    }
    struct Item: Identifiable {
        let id: UUID
        let url: URL
        var state: State
    }
    @Published private(set) var items: [Item] = []

    func begin(_ url: URL, progress: Progress) -> UUID {
        let id = UUID()
        items.insert(Item(id: id, url: url, state: .writing(progress)), at: 0)
        return id
    }

    func update(_ id: UUID, _ state: State) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].state.active else { return }
        items[index].state = state
        // Never evict a live transfer, even if many short exports finish after it.
        let expired = Set(items.filter { !$0.state.active }.dropFirst(8).map(\.id))
        if !expired.isEmpty { items.removeAll { expired.contains($0.id) } }
    }

    func clearFinished() { items.removeAll { !$0.state.active } }
}

struct WebExportShelf: View {
    @ObservedObject var history: WebExportHistory
    let cancel: (UUID) -> Void
    @State private var showing = false
    @State private var revealIssue: String?
    var body: some View {
        if let headline = history.items.first(where: { $0.state.active }) ?? history.items.first {
            HStack(spacing: Theme.Space.s) {
                Image(systemName: symbol(headline.state)).foregroundStyle(tint(headline.state))
                Text(headline.url.lastPathComponent).font(Theme.secondary.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(status(headline.state)).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 6)
                if case .writing(let progress) = headline.state {
                    ProgressView(progress).labelsHidden().frame(width: 64).controlSize(.small)
                }
                if case .saved = headline.state {
                    Button { reveal(headline.url) } label: { Image(systemName: "magnifyingglass").glyphTarget() }
                        .buttonStyle(.borderless).help(tr("Show in Finder")).accessibilityLabel(tr("Show in Finder"))
                }
                Button { showing.toggle() } label: {
                    Label(tr("Exports (%@)", String(history.items.count)), systemImage: "tray.and.arrow.down")
                }
                .buttonStyle(PillButtonStyle()).controlSize(.small)
                .accessibilityIdentifier("web-export-history")
                .popover(isPresented: $showing, arrowEdge: .top) { detail }
            }
            .padding(.horizontal, Theme.Space.m).frame(height: 36)
            .background(Theme.canvasDeep).overlay(alignment: .top) { Divider() }
            .alert(tr("Can't show this file"), isPresented: Binding(get: { revealIssue != nil }, set: { if !$0 { revealIssue = nil } })) {
                Button(tr("Close")) { revealIssue = nil }
            } message: { Text(revealIssue ?? "") }
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack {
                Text(tr("Session exports")).font(Theme.heading)
                Spacer()
                Button(tr("Clear finished records")) {
                    history.clearFinished()
                    if history.items.isEmpty { showing = false }
                }.buttonStyle(PillButtonStyle(.inline)).controlSize(.small)
                .disabled(!history.items.contains { !$0.state.active })
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    ForEach(history.items) { item in
                        HStack(alignment: .top, spacing: Theme.Space.s) {
                            Image(systemName: symbol(item.state)).foregroundStyle(tint(item.state)).frame(width: 17)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.url.lastPathComponent).font(Theme.rowTitle).lineLimit(2)
                                Text(item.url.deletingLastPathComponent().path).font(Theme.caption)
                                    .foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle).help(item.url.path)
                                if case let .failed(message) = item.state {
                                    Text(message).font(Theme.caption).foregroundStyle(Theme.caution).textSelection(.enabled)
                                } else {
                                    Text(status(item.state)).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                                }
                            }
                            Spacer(minLength: 4)
                            switch item.state {
                            case .saved:
                                Button(tr("Show in Finder")) { reveal(item.url) }.buttonStyle(PillButtonStyle(.inline)).controlSize(.small)
                            case .writing:
                                Button(tr("Cancel")) { cancel(item.id) }.buttonStyle(PillButtonStyle()).controlSize(.small)
                            default: EmptyView()
                            }
                        }
                    }
                }
            }.frame(height: min(270, max(68, CGFloat(history.items.count) * 70)))
        }.padding(Theme.Space.l).frame(width: 390)
    }

    private func reveal(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            revealIssue = tr("File no longer at %@", url.path)
        }
    }

    private func status(_ state: WebExportHistory.State) -> String {
        switch state {
        case .writing: return tr("Exporting…")
        case .stopping: return tr("Stopping…")
        case .saved: return tr("Saved")
        case .cancelled: return tr("Cancelled")
        case .failed: return tr("Export failed")
        }
    }

    private func symbol(_ state: WebExportHistory.State) -> String {
        switch state {
        case .writing, .stopping: return "arrow.down.circle"
        case .saved: return "checkmark.circle"
        case .cancelled: return "minus.circle"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private func tint(_ state: WebExportHistory.State) -> Color {
        switch state {
        case .saved: return Theme.good
        case .failed: return Theme.caution
        default: return Theme.textSecondary
        }
    }
}
