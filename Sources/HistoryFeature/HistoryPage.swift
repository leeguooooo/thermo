import ModuleKit
import ThermoUI
import NativeFeatureAPI
import AgentCore
import AppKit
import CleanKit
import SwiftUI
import ThermoL10n

@MainActor
final class HistoryModel: ObservableObject {
    let work=FeatureTasks()
    @Published private(set) var records: [OperationRecord] = []
    @Published private(set) var loaded = false
    @Published private(set) var reading = false
    @Published private(set) var readIssue: String?
    @Published var busy = false
    @Published var notice: String?
    @Published var filters = HistoryFilters()
    @Published private(set) var restoreReview: TrashRestore?
    @Published private(set) var restoreReviewIssue: String?
    @Published private(set) var reviewingRestore = false
    private var restoreReviewGeneration = UUID(), restoreReviewInFlight = false
    private var restoreReviewTarget: String?
    private var pendingRestoreReview: OperationRecord?
    private let services: any HistoryServices
    private var readAgain = false
    init(enabled: @escaping () -> Bool = { true }, services: any HistoryServices) {
        work.enabled = enabled
        self.services = services
    }

    /// The newest records of every kind. One limit for all of them let frequent automatic entries push
    /// a cleanup that can still be restored out of the list, where no filter could bring it back.
    nonisolated static func recent(_ records: [OperationRecord], perKind: Int = 300) -> [OperationRecord] {
        var kept: [String: Int] = [:]
        return records.filter { kept[$0.feature, default: 0] += 1; return kept[$0.feature]! <= perKind }
    }

    func load() {
        guard work.acceptsWork else{return}
        guard !reading else { readAgain = true; return }
        reading = true
        let services = services
        work.run(priority: .userInitiated) {
            let report = services.read()
            await MainActor.run {
                self.reading = false
                guard self.work.acceptsWork else{return}
                if self.readAgain { self.readAgain = false; self.load(); return }
                if report.complete { self.records = Self.recent(report.records) }
                else {
                    var seen = Set<String>()
                    self.records = Self.recent((report.records + self.records).filter { seen.insert($0.id).inserted }
                        .sorted { $0.time > $1.time })
                }
                self.readIssue = report.complete ? nil : tr("History is incomplete: %1$@", report.issues.joined(separator: "\n"))
                self.loaded = true
            }
        }
    }

    func prepareRestore(_ record: OperationRecord) {
        guard work.acceptsWork,!busy, record.undo?.kind == "trashBatch", let id = record.undo?.ref else { return }
        restoreReviewTarget = id
        restoreReviewGeneration = UUID(); restoreReview = nil; restoreReviewIssue = nil; reviewingRestore = true
        if restoreReviewInFlight { pendingRestoreReview = record; return }
        readRestoreReview(record)
    }

    private func readRestoreReview(_ record: OperationRecord) {
        guard work.acceptsWork,let id = record.undo?.ref else { return }
        let generation = restoreReviewGeneration, services = services
        restoreReviewInFlight = true
        work.run(priority: .userInitiated) {
            let result = Result { try services.reviewRestore(batch: id) }
            await MainActor.run {
                self.restoreReviewInFlight = false
                guard self.work.acceptsWork else{return}
                if let pending = self.pendingRestoreReview {
                    self.pendingRestoreReview = nil; self.readRestoreReview(pending); return
                }
                guard self.restoreReviewGeneration == generation else { return }
                self.reviewingRestore = false
                switch result {
                case .success(let review) where review.id == id && review.dryRun && review.reviewIdentity != nil:
                    self.restoreReview = review
                case .success:
                    self.restoreReviewIssue = tr("Restore review is unavailable; review the batch again.")
                case .failure(let error): self.restoreReviewIssue = error.localizedDescription
                }
            }
        }
    }

    func cancelRestoreReview(for id: String? = nil) {
        guard id == nil || restoreReviewTarget == id else { return }
        restoreReviewTarget = nil
        restoreReviewGeneration = UUID(); pendingRestoreReview = nil
        restoreReview = nil; restoreReviewIssue = nil; reviewingRestore = false
    }

    /// Puts recorded items back; replacements, missing items and original-path conflicts are skipped.
    func restore(_ record: OperationRecord, review: TrashRestore) {
        guard work.acceptsWork,!busy, record.undo?.kind == "trashBatch", let id = record.undo?.ref else { return }
        guard review.id == id, review.dryRun, review.reviewIdentity != nil,
              review.items.contains(where: { $0.status == "restored" }) else {
            notice = tr("Restore review is unavailable; review the batch again."); return
        }
        busy = true
        let operation: any HistoryRestoration
        do { operation = try services.beginRestore(batch: id, review: review) }
        catch { busy = false; notice = error.localizedDescription; return }
        work.run(priority: .userInitiated, onSkipped: { [self] in
            operation.cancelBeforeStart()
            busy = false
        }) {
            let text: String
            do {
                let result = try await operation.perform()
                let restored = result.items.filter { $0.status == "restored" }.count
                let already = result.items.filter { $0.status == "alreadyRestored" }.count
                let others = result.items.filter { $0.status != "restored" && $0.status != "alreadyRestored" }
                text = ([tr("%1$@ of %2$@ items put back.", String(restored), String(result.items.count - already))]
                        + (already > 0 ? [tr("%1$@ items were already at their original locations.", String(already))] : [])
                        + others.map { FS.tilde($0.original) + ": " + ($0.reason ?? $0.status) } + (result.issues ?? [])).joined(separator: "\n")
            } catch { text = error.localizedDescription }
            await MainActor.run {
                self.notice = text; self.busy = false
                self.load()
            }
        }
    }
    func stopFeature() {work.stop();readAgain=false;cancelRestoreReview()}
    func finishFeatureStop() async {
        await work.finish()
        // The kernel's persistent journal remains available for recovery after re-enabling.
        records=[];loaded=false;reading=false;readIssue=nil;notice=nil;filters = .init()
        restoreReviewInFlight=false;restoreReviewTarget=nil;pendingRestoreReview=nil
    }

}

/// Every change Thermo made, newest first, each with where it is undone. Entries moved to the
/// Trash in a recorded batch are put back from here; the others open the place that restores them.
struct HistoryPage: View {
    @ObservedObject var model: HistoryModel
    let services: any HistoryServices
    @State private var expanded: Set<String> = []
    @State private var restoring: OperationRecord?
    private var feature: String { model.filters.feature }
    private var query: String { model.filters.query }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `--expand-rows N` (offscreen snapshots only): open the first N rows so their details can be reviewed.
    func expandForSnapshot() {
        let args = CommandLine.arguments
        guard expanded.isEmpty, let i = args.firstIndex(of: "--expand-rows"), i + 1 < args.count, let n = Int(args[i + 1]) else { return }
        let ids = model.records.prefix(n).map(\.id)
        DispatchQueue.main.async { expanded.formUnion(ids) }
    }

    var body: some View {
        let counts = featureCounts
        return WindowPage(title: tr("History"), subtitle: tr("Every change Thermo made, and where to undo it."), trailing: {
            Button { model.load() } label: { Label(tr("Refresh"), systemImage: "arrow.clockwise") }
                .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(model.busy || model.reading)
        }) {
            if !model.records.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    HStack(spacing: Theme.Space.m) {
                        SearchField(text: $model.filters.query)
                        if counts.count > 1 || !feature.isEmpty {
                            Menu {
                                Button(tr("All kinds")) { model.filters.feature = "" }
                                Divider()
                                ForEach(counts, id: \.0) { f, n in
                                    Button(Self.featureName(f) + " (\(n))") { model.filters.feature = f }
                                }
                            } label: {
                                Label(feature.isEmpty ? tr("All kinds") : Self.featureName(feature), systemImage: "line.3.horizontal.decrease")
                            }
                            .menuStyle(.button).controlSize(.small).fixedSize().help(tr("Show one kind of change"))
                        }
                        if model.busy || model.reading { ProgressView().controlSize(.small) }
                    }
                    HStack(spacing: Theme.Space.m) {
                        Picker(tr("Outcome"), selection: $model.filters.outcome) {
                            ForEach(HistoryOutcome.allCases, id: \.self) { option in Text(option.title).tag(option) }
                        }.labelsHidden().fixedSize().controlSize(.small).accessibilityLabel(tr("Outcome"))
                        Picker(tr("Recovery records"), selection: $model.filters.recovery) {
                            ForEach(HistoryRecovery.allCases, id: \.self) { option in Text(option.title).tag(option) }
                        }.labelsHidden().fixedSize().controlSize(.small).accessibilityLabel(tr("Recovery records"))
                        Spacer(minLength: 0)
                        if model.filters != .init() {
                            Button(tr("Clear filters")) { model.filters = .init() }
                                .buttonStyle(.link).controlSize(.small)
                        }
                    }
                }
            }
            if let notice = model.notice { NoticeBanner(text: notice) { model.notice = nil } }
            if let issue = model.readIssue { NoticeBanner(text: issue) }
            if !model.loaded {
                SkeletonList(rows: 5)
            } else if model.records.isEmpty {
                InspectorPanel {
                    EmptyState(symbol: "clock.arrow.circlepath",
                               title: tr(model.readIssue == nil ? "No operations recorded yet." : "No verified history records are available."),
                               detail: model.readIssue == nil ? tr("Cleanups, uninstalls, agent fixes, Claude resets, privacy changes and tab batches will appear here.") : nil)
                }
            } else {
                let _ = expandForSnapshot()
                let groups = days
                if groups.isEmpty {
                    EmptyState(symbol: "magnifyingglass", title: tr("No matching items"))
                }
                ForEach(groups, id: \.0) { day, records in
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        SectionHeader(title: day) {
                            Text(trCount(records.count, "%1$@ item", "%1$@ items")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                        }
                        InspectorPanel {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                                    if index > 0 { InspectorDivider(inset: 42) }
                                    row(record)
                                }
                            }
                        }
                    }
                }
            }
            Label(FS.tilde(services.journalURL.path), systemImage: "doc.text")
                .font(Theme.mono).foregroundStyle(Theme.textTertiary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
        .onAppear { model.load() }
        .sheet(item: $restoring) { record in restoreSheet(record) }
    }

    var days: [(String, [OperationRecord])] {
        let calendar = Calendar.current
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = model.records.filter { record in
            model.filters.outcome.includes(record) && model.filters.recovery.includes(record)
                && (feature.isEmpty || record.feature == feature) && Self.matches(record, search: search)
        }
        let groups = Dictionary(grouping: shown) { calendar.startOfDay(for: $0.time) }
        return groups.keys.sorted(by: >).map { day in
            let title = calendar.isDateInToday(day) ? tr("Today") : calendar.isDateInYesterday(day) ? tr("Yesterday")
                : day.text(date: .abbreviated, time: .omitted)
            return (title, groups[day]!.sorted { $0.time > $1.time })
        }
    }

    static func matches(_ record: OperationRecord, search: String) -> Bool {
        guard !search.isEmpty else { return true }
        func contains(_ text: String?) -> Bool { text?.localizedCaseInsensitiveContains(search) == true }
        return contains(record.subject) || contains(record.title) || contains(record.id)
            || contains(featureName(record.feature)) || record.items.contains { contains($0.target) || contains($0.detail) }
    }

    var featureCounts: [(String, Int)] {
        model.records.reduce(into: [String: Int]()) { $0[$1.feature, default: 0] += 1 }.map { ($0.key, $0.value) }
            .sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
    }

    static func featureName(_ f: String) -> String {
        switch f {
        case "modules": return tr("Modules")
        case "clean": return tr("Disk Cleanup")
        case "apps": return tr("Software")
        case "space": return tr("Space Lens")
        case "agents": return tr("AI Agent Diagnostics")
        case "claudeReset": return tr("Claude reset")
        case "privacy": return tr("Privacy")
        case "tabs": return tr("Tab groups")
        case "worktrees": return tr("Worktrees")
        case "archive": return tr("Saved tabs")
        case "pulse": return tr("Stopped programs")
        case "memory": return tr("Memory")
        case "history": return tr("Undo")
        case "power": return tr("Keep awake")
        case "battery": return tr("Battery charging protection")
        case "search": return tr("Search apps and files")
        case "fans": return tr("Fans")
        case "network": return tr("Network low latency")
        default: return f
        }
    }

    static func symbol(_ r: OperationRecord) -> String {
        switch r.feature {
        case "modules": return "puzzlepiece.extension"
        case "clean": return "sparkles"
        case "apps": return "square.grid.2x2"
        case "space": return "square.grid.3x3.topleft.filled"
        case "agents": return "stethoscope"
        case "claudeReset": return "arrow.counterclockwise.circle"
        case "privacy": return "hand.raised"
        case "tabs": return "rectangle.stack"
        case "worktrees": return "arrow.triangle.branch"
        case "archive": return "externaldrive.connected.to.line.below"
        case "pulse": return "stop.circle"
        case "memory": return "memorychip"
        case "history": return "arrow.uturn.backward"
        case "power": return "cup.and.saucer"
        case "battery": return "battery.75percent"
        case "search": return "magnifyingglass"
        case "fans": return "fan"
        case "network": return "wifi"
        default: return "clock"
        }
    }

    func row(_ r: OperationRecord) -> some View {
        let open = expanded.contains(r.id)
        let failed = r.outcome != "succeeded"
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: Theme.Space.m) {
                Image(systemName: Self.symbol(r)).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(failed ? Theme.caution : Theme.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.surfaceRaised))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(r.title).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                        if failed { StatusTag(text: r.outcomeText, color: Theme.caution) }
                    }
                    Text(([r.time.text(date: .omitted, time: .shortened), r.subject, r.items.count > 1 ? tr("%1$@ items", String(r.items.count)) : nil, r.sizeText]
                        .compactMap { $0 }).joined(separator: " · "))
                        .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: Theme.Space.s)
                action(r)
                Button { withAnimation(Theme.standard.unlessReduced(reduceMotion)) { if open { expanded.remove(r.id) } else { expanded.insert(r.id) } } } label: {
                    DisclosureChevron(expanded: open).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(open ? tr("Hide details") : tr("Show details")).accessibilityHint(r.title)
            }
            if open {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    if let undo = r.restorableHere ? tr("Can be put back from here.") : r.undoText {
                        Label(undo, systemImage: "arrow.uturn.backward").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true).padding(.bottom, Theme.Space.xs)
                    }
                    HistoryImpact(record: r, parentSearch: query)

                }
                .padding(.leading, 36).padding(.top, Theme.Space.s)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, Theme.Space.m + 2).padding(.vertical, Theme.Space.s + 2)
        .hoverHighlight()
    }

    /// The host resolves complete follow-up transactions; the feature owns its restore sheet.
    @ViewBuilder func action(_ record: OperationRecord) -> some View {
        if record.undo?.kind == "trashBatch" {
            Button(tr("Restore…")) { restoring = record }
                .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(model.busy).fixedSize()
        } else if let action = services.followUp(for: record) {
            if let symbol = action.symbol {
                Button(action: action.perform) { Image(systemName: symbol).glyphTarget() }
                    .buttonStyle(.plain).foregroundStyle(Theme.textSecondary)
                    .accessibilityLabel(action.title).help(action.title)
            } else {
                Button(action.title, action: action.perform)
                    .buttonStyle(PillButtonStyle()).controlSize(.small).fixedSize()
            }
        }
    }

    func restoreSheet(_ r: OperationRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Put these back from the Trash?")).font(Theme.heading)
            Text(r.title + (r.subject.map { " · " + $0 } ?? "")).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
            if model.reviewingRestore { NoticeBanner(text: tr("Reviewing the current Trash batch…"), busy: true) }
            if let issue = model.restoreReviewIssue {
                NoticeBanner(text: issue)
                Button(tr("Retry")) { model.prepareRestore(r) }.buttonStyle(PillButtonStyle())
            }
            if let review = model.restoreReview {
                InspectorPanel {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(review.items.enumerated()), id: \.offset) { _, item in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(FS.tilde(item.original)).font(Theme.mono).textSelection(.enabled)
                                    if item.status != "restored" {
                                        Text(item.reason ?? tr("This item will stay in the Trash")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                                    }
                                }
                            }
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(minHeight: 100, maxHeight: 240)
                }
            }
            Text(tr("Only recorded items still in the Trash are put back when their original locations are empty; other items are skipped and listed."))
                .font(Theme.secondary).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(tr("Cancel")) { restoring = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(tr("Restore")) {
                    if let review = model.restoreReview { restoring = nil; model.restore(r, review: review) }
                }.buttonStyle(PillButtonStyle(prominent: true))
                    .disabled(model.busy || model.reviewingRestore || model.restoreReview?.items.contains(where: { $0.status == "restored" }) != true)
            }
        }
        .onAppear { model.prepareRestore(r) }
        .onDisappear { model.cancelRestoreReview(for: r.undo?.ref) }
        .padding(24).frame(width: 520)
        .background(Theme.canvas)
        .preferredColorScheme(.dark)
    }
}
