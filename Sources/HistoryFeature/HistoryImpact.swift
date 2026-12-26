import AgentCore
import CleanKit
import SwiftUI
import ThermoL10n
import ThermoUI

enum HistoryOutcome: String, CaseIterable {
    case all, succeeded, partial, failed
    var title: String {
        switch self {
        case .all: return tr("All outcomes")
        case .succeeded: return tr("done")
        case .partial: return tr("partly done")
        case .failed: return tr("failed")
        }
    }
    func includes(_ record: OperationRecord) -> Bool {
        self == .all || rawValue == record.outcome
    }
}

enum HistoryRecovery: CaseIterable {
    case all, recorded, trashBatch, unrecorded
    var title: String {
        switch self {
        case .all: return tr("All recovery options")
        case .recorded: return tr("Has recovery record")
        case .trashBatch: return tr("Has Trash restore record")
        case .unrecorded: return tr("No recovery record")
        }
    }
    func includes(_ record: OperationRecord) -> Bool {
        switch self {
        case .all: return true
        case .recorded: return record.undo != nil
        case .trashBatch: return record.restorableHere
        case .unrecorded: return record.undo == nil
        }
    }
}

/// What the list is narrowed to. Kept with the model, so opening a record's page and going Back finds the same list.
struct HistoryFilters: Equatable {
    /// Empty: every kind. Automatic tab grouping writes an entry every few minutes, so one kind can bury the rest.
    var feature = ""
    var query = ""
    var outcome = HistoryOutcome.all
    var recovery = HistoryRecovery.all
}

struct HistoryImpact: View {
    let record: OperationRecord
    let parentSearch: String
    @State private var search: String
    @State private var exceptionsOnly: Bool
    @State private var limit = 12

    init(record: OperationRecord, parentSearch: String) {
        self.record = record
        self.parentSearch = parentSearch
        let initial = Self.itemSearch(parentSearch, in: record)
        _search = State(initialValue: initial)
        _exceptionsOnly = State(initialValue: initial.isEmpty && record.outcome != "succeeded" && record.items.contains(where: Self.needsAttention))
    }

    static func needsAttention(_ item: OperationRecord.Item) -> Bool {
        item.status == "failed" || item.status == "partial" || item.status == "skipped"
    }
    static func matches(_ item: OperationRecord.Item, search: String) -> Bool {
        search.isEmpty || item.target.localizedCaseInsensitiveContains(search)
            || item.detail?.localizedCaseInsensitiveContains(search) == true
    }
    static func itemSearch(_ query: String, in record: OperationRecord) -> String {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && record.items.contains(where: { matches($0, search: text) }) ? text : ""
    }

    var body: some View {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let exceptions = record.items.filter(Self.needsAttention).count
        let indices = record.items.indices.filter {
            (!exceptionsOnly || Self.needsAttention(record.items[$0])) && Self.matches(record.items[$0], search: term)
        }
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if record.items.count > 1 {
                HStack(spacing: Theme.Space.s) {
                    Text(tr("Affected items")).font(Theme.rowTitle)
                    Text("\(indices.count) / \(record.items.count)").font(Theme.mono).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    if exceptions > 0 {
                        Toggle(tr("Exceptions only"), isOn: $exceptionsOnly).toggleStyle(.checkbox).font(Theme.caption)
                    }
                }
            }
            if record.items.count > 12 || !search.isEmpty || !Self.itemSearch(parentSearch, in: record).isEmpty {
                SearchField(text: $search, prompt: tr("Find a path or reason"), shortcut: false)
            }
            if indices.isEmpty {
                Text(tr("No matching items")).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
            }
            ForEach(Array(indices.prefix(limit)), id: \.self) { i in
                let item = record.items[i]
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: symbol(for: item.status)).font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Self.needsAttention(item) ? Theme.caution : Theme.textTertiary)
                            .accessibilityLabel(tr(item.status))
                        Text(FS.tilde(item.target)).font(Theme.mono).foregroundStyle(Theme.textPrimary)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        if let bytes = item.bytes { Text(ByteFormat.string(bytes)).font(Theme.caption.monospacedDigit()) }
                    }
                    if let detail = item.detail, !detail.isEmpty {
                        Text(record.feature == "tabs" && Int(detail) != nil ? trCount(Int(detail)!, "%1$@ tab", "%1$@ tabs") : tr(detail))
                            .font(Theme.caption).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                            .padding(.leading, 18)
                    }
                }
            }
            if indices.count > limit {
                Button(tr("Show more")) { limit += 24 }.buttonStyle(.link).controlSize(.small)
            }
        }
        .onChange(of: parentSearch) { value in
            search = Self.itemSearch(value, in: record)
            if !search.isEmpty { exceptionsOnly = false }
        }
        .onChange(of: search) { _ in limit = 12 }
        .onChange(of: exceptionsOnly) { _ in limit = 12 }
    }

    private func symbol(for status: String) -> String {
        switch status {
        case "done": return "checkmark.circle"
        case "skipped": return "minus.circle"
        case "partial": return "circle.lefthalf.filled"
        case "failed": return "xmark.circle"
        default: return "circle"
        }
    }
}
