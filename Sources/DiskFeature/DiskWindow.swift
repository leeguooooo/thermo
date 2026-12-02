import LocalAIUI
import ThermoUI
import AppKit
import CleanKit
import SwiftUI
import ThermoL10n

enum DiskPage: Hashable {
    case home, overview
    case category(CleanCategory)

    /// `--page` values for `Thermo --disk`: home, overview, or a category id (ai-sessions, projects…).
    init?(argument: String) {
        switch argument {
        case "home": self = .home
        case "overview": self = .overview
        default:
            guard let c = CleanCategory(rawValue: argument) else { return nil }
            self = .category(c)
        }
    }
}

extension DiskModel {
    /// One line per item for the confirmation: how it goes, size, name, paths.
    var planLines: [String] { planLines(for: selectedItems) }

    func planLines(for items: [CleanItem]) -> [String] {
        items.flatMap { i -> [String] in
            let native=i.runsNativeClean(.auto) ? i.native : nil
            let deleted=i.paths.filter { native?.owns($0) != true }
            let how=native != nil ? tr("tool clean") : !(i.commands ?? []).isEmpty ? tr("permanent tool removal") : !RemovalMode.auto.trashes(i) ? tr("delete") : tr("trash")
            let paths=trCount(deleted.count,"%1$@ path","%1$@ paths")
            var lines=["\(how) · \(ByteFormat.string(i.bytes)) · \(i.title)" + (!deleted.isEmpty ? " (\(paths))" : "")]
            if let native {
                for run in native.runs {
                    lines.append("    " + tr("%1$@: %2$@", tr("Tool-managed locations"), FSPath.tilde(run.folder)))
                    lines.append("    " + tr("runs `%1$@`", run.commandLine))
                }
            } else if let fallback=i.native?.fallback { lines.append("    " + fallback) }
            lines += deleted.map { "    " + FSPath.tilde($0) }
            lines += (i.commandScope ?? []).map { "    " + tr("%1$@: %2$@", tr("Tool-managed locations"), FSPath.tilde($0)) }
            lines += (i.commands ?? []).map { "    " + $0.joined(separator: " ") }
            return lines
        }
    }

    var confirmSummary: String { confirmSummary(for: selectedItems) }

    func confirmSummary(for items: [CleanItem]) -> String {
        let trash = items.filter { RemovalMode.auto.trashes($0) && ($0.commands ?? []).isEmpty }
        let toolItems = items.filter { !($0.commands ?? []).isEmpty }
        var parts = [trCount(items.count, "%1$@ item.", "%1$@ items.")]
        let deletesPaths=items.contains { item in
            guard !RemovalMode.auto.trashes(item) else { return false }
            let native=item.runsNativeClean(.auto) ? item.native : nil
            return item.paths.contains { native?.owns($0) != true }
        }
        if deletesPaths { parts.append(tr("Caches and build output are deleted.")) }
        if !trash.isEmpty {
            parts.append(trCount(trash.count, "%1$@ item with your data (sessions, models, worktrees) goes to the Trash.",
                                 "%1$@ items with your data (sessions, models, worktrees) go to the Trash."))
        }
        if !toolItems.isEmpty { parts.append(tr("Tool-managed items are removed permanently; they do not go to the Trash.")) }
        if items.contains(where: { $0.runsNativeClean(.auto) }) {
            parts.append(tr("Tool cache cleanup is permanent and does not use the Trash. Required files may remain."))
        }
        return parts.joined(separator: " ")
    }

    var confirmationIsDestructive: Bool { confirmationIsDestructive(for: selectedItems) }

    func confirmationIsDestructive(for items: [CleanItem]) -> Bool {
        items.contains { !($0.commands ?? []).isEmpty || (!RemovalMode.auto.trashes($0) && !$0.paths.isEmpty) }
    }

    var safeItems: [CleanItem] { (report?.items ?? []).filter { $0.automaticallySelected && isEligible($0) } }
    var safeBytes: Int64 { safeItems.reduce(0) { $0 + $1.bytes } }

    func selectSafe() { selected = Set(safeItems.map(\.id)) }

    func selectVisibleSafe(_ visibleIDs: Set<String>) {
        guard acceptsWork, !scanning, !cleaning else { return }
        for item in safeItems where visibleIDs.contains(item.id) && !selected.contains(item.id) { toggle(item) }
    }
}

/// Shared by the main window and the opt-in native UI acceptance harness.
struct DiskCleanConfirmation: View {
    let review: DiskCleanupReview
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        ConfirmSheet(title: tr("Clean %1$@?", ByteFormat.string(review.bytes)), summary: review.summary,
                     destructive: review.destructive, heading: tr("What will be removed"),
                     lines: review.lines,
                     footnote: tr("Removed items are listed in ~/Library/Logs/Thermo/clean.log. Targets are checked again before each operation; checks do not seal all folder contents."),
                     confirmTitle: tr("Clean"), confirm: confirm, cancel: cancel)
    }
}

struct DiskProtectionNotice: View {
    @ObservedObject var model: DiskModel
    var body: some View {
        if let notice = model.protectionNotice {
            HStack(alignment: .top) {
                Label(notice, systemImage: "shield.checkered").fixedSize(horizontal: false, vertical: true)
                Spacer()
                if model.protectionUndo != nil {
                    Button(tr("Undo")) { model.undoProtection() }
                        .disabled(model.cleaning || model.scanning).buttonStyle(PillButtonStyle())
                }
            }.font(Theme.body).foregroundStyle(Theme.textPrimary).padding(Theme.Space.m + 2).glass()
        }
    }
}

/// Keep execution feedback visible on the page from which cleanup was started.
struct DiskCleanupResult: View {
    @ObservedObject var model: DiskModel
    var body: some View {
        if let result = model.lastResult {
            VStack(alignment: .leading, spacing: 8) {
                Text(result).font(Theme.body).foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Button(tr("Show log")) { model.openLog() }.buttonStyle(PillButtonStyle()).controlSize(.small)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(Theme.Space.m + 2)
                .glass()
        }
    }
}

enum DiskStyle {
    /// "1.2 GB" or "4 KB · 1.5 GB waiting for apps to quit": what is held back is said, not hidden.
    static func categoryStatus(_ r: ScanReport, _ c: CleanCategory) -> String {
        let waiting = r.blockedBytes(in: c)
        let ready = ByteFormat.string(r.bytes(in: c))
        return waiting > 0 ? tr("%1$@ · %2$@ held back", ready, ByteFormat.string(waiting)) : ready
    }

    static func icon(_ c: CleanCategory) -> String {
        switch c {
        case .aiSessions: return "bubble.left.and.text.bubble.right.fill"
        case .agentWorktrees: return "arrow.triangle.branch"
        case .aiModels: return "cpu.fill"
        case .aiCaches: return "sparkles"
        case .devCaches: return "hammer.fill"
        case .xcode: return "swift"
        case .projects: return "folder.fill"
        case .browsers: return "globe"
        case .system: return "gearshape.fill"
        }
    }

    static func tint(_ c: CleanCategory) -> Color {
        switch c {
        case .aiSessions: return Color(red: 0.62, green: 0.42, blue: 1.0)
        case .agentWorktrees: return Color(red: 0.45, green: 0.72, blue: 1.0)
        case .aiModels: return Color(red: 0.95, green: 0.42, blue: 0.75)
        case .aiCaches: return Color(red: 0.45, green: 0.5, blue: 1.0)
        case .devCaches: return Color(red: 1.0, green: 0.62, blue: 0.25)
        case .xcode: return Color(red: 0.25, green: 0.62, blue: 1.0)
        case .projects: return Color(red: 0.3, green: 0.8, blue: 0.6)
        case .browsers: return Color(red: 0.25, green: 0.78, blue: 0.9)
        case .system: return Color(red: 0.6, green: 0.65, blue: 0.75)
        }
    }

    static func safety(_ s: Safety, info: Bool) -> (String, Color) {
        if info { return (tr("info"), Theme.accent) }
        switch s {
        case .safe: return (tr("safe"), Theme.good)
        case .review: return (tr("review"), Theme.caution)
        case .risky: return (tr("risky"), Theme.danger)
        }
    }
}

// MARK: - Home

struct DiskHome: View {
    @ObservedObject var model: DiskModel
    let open: (CleanCategory) -> Void
    let clean: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                PageHeader(title: tr("Smart Scan")) {
                    CleanupProtectionsButton(disk: model)
                }
                hero
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    if let r = model.report, !r.items.isEmpty {
                        SectionHeader(title: tr("Disk Cleanup")) {
                            if let days = r.claudeCleanupDays {
                                InfoButton(text: tr("Claude Code deletes its own sessions after %1$@ days (cleanupPeriodDays).", String(days)))
                            }
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: Theme.Space.m)], spacing: Theme.Space.m) {
                            ForEach(CleanCategory.allCases, id: \.self) { c in
                                let inCat = r.items.filter { $0.category == c && $0.cleanable }
                                let waiting = r.blockedBytes(in: c)
                                // A category whose items all wait for an app to quit still shows, with that said.
                                if !inCat.isEmpty || waiting > 0 {
                                    CategoryCard(symbol: DiskStyle.icon(c), color: DiskStyle.tint(c), title: c.title,
                                                 status: DiskStyle.categoryStatus(r, c), statusColor: Theme.textSecondary,
                                                 count: inCat.count) { open(c) }
                                }
                            }
                        }
                    }
                    if model.report?.cancelled == true {
                        Label(tr("Scan stopped. These are partial results."), systemImage: "pause.circle")
                            .font(Theme.body).foregroundStyle(Theme.caution)
                    }
                    if model.loadingSaved {
                        NoticeBanner(text: tr("Loading saved results…"), busy: true)
                    }
                    if let why = model.error ?? model.report?.whitelistError {
                        Label(why, systemImage: "exclamationmark.triangle").font(Theme.body).foregroundStyle(Theme.danger)
                    }
                    if let denied = model.report?.denied, !denied.isEmpty {
                        HStack(spacing: Theme.Space.m) {
                            Label(tr("%1$@ locations could not be read. Results may be incomplete.", String(denied.count)), systemImage: "lock.shield")
                                .font(Theme.body).foregroundStyle(Theme.caution)
                            Spacer(minLength: Theme.Space.s)
                            Button(tr("Open Full Disk Access")) { model.openFullDiskAccess() }.buttonStyle(PillButtonStyle()).controlSize(.small)
                        }
                        .padding(Theme.Space.m + 2).glass()
                    }
                    DiskProtectionNotice(model: model)
                    DiskCleanupResult(model: model)
                    if let report = model.report { scanInsights(report) }
                }
            }
            .frame(maxWidth: Theme.pageWidth, alignment: .leading)
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, Theme.pageTop)
            .padding(.bottom, Theme.Space.xxl)
            .frame(maxWidth: .infinity)
        }
    }

    /// Context next to the scan: what sits outside folder totals, and what grew since last time.
    @ViewBuilder func scanInsights(_ report: ScanReport) -> some View {
        if report.spaceContext != nil || report.changesSince != nil {
            HStack(alignment: .top, spacing: Theme.Space.m) {
                if let c = report.spaceContext {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        HStack(spacing: Theme.Space.xs) {
                            Text(tr("Outside folder totals")).font(Theme.sectionTitle).foregroundStyle(Theme.textSecondary)
                            InfoButton(text: tr("These share the APFS container and must not be added to folder totals. No process attribution is inferred."))
                        }
                        Text(tr("Swap files: %1$@ · runtime images: %2$@ · purgeable estimate: %3$@",
                                c.swapFiles.map(ByteFormat.string) ?? "—", c.simulatorRuntimes.map(ByteFormat.string) ?? "—",
                                c.purgeable.map(ByteFormat.string) ?? "—"))
                            .font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(Theme.Space.m + 2).glass()
                }
                if let since = report.changesSince, let growth = report.growth {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        Text(tr("Changes since %1$@ (same scan scope)", AgeFormat.string(since))).font(Theme.sectionTitle)
                            .foregroundStyle(Theme.textSecondary)
                        ForEach(Array(growth.prefix(5)), id: \.id) { change in
                            HStack(spacing: Theme.Space.s) {
                                Text(change.title).font(Theme.secondary).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                Spacer(minLength: Theme.Space.s)
                                Text((change.changeBytes > 0 ? "+" : "−") + ByteFormat.string(abs(change.changeBytes)))
                                    .font(Theme.secondary.monospacedDigit())
                                    .foregroundStyle(change.changeBytes > 0 ? Theme.caution : Theme.good)
                            }
                        }
                        if growth.isEmpty { Text(tr("No measured size changes")).font(Theme.secondary).foregroundStyle(Theme.textTertiary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(Theme.Space.m + 2).glass()
                }
            }
        }
    }

    @ViewBuilder var hero: some View {
        if model.cleaning {
            scanPanel(symbol: "trash", tone: Theme.caution, title: tr("Cleaning…"), detail: model.cleaningStep) {
                ProgressView(value: Double(model.cleaningDone), total: Double(max(1, model.cleaningTotal)))
                    .progressViewStyle(.linear).tint(Theme.caution)
            }
        } else if model.scanning {
            scanPanel(symbol: "magnifyingglass", tone: Theme.accent,
                      title: model.report.map { tr("%1$@ found so far", ByteFormat.string($0.totalBytes)) } ?? tr("Looking for space you can free…"),
                      detail: model.progress) {
                HStack(spacing: Theme.Space.s) {
                    ProgressView().controlSize(.small)
                    Button(tr("Stop")) { model.stop() }.buttonStyle(PillButtonStyle()).disabled(model.stopping)
                    if !model.safeItems.isEmpty {
                        Button(tr("Clean %1$@", ByteFormat.string(model.safeBytes))) {
                            model.selectSafe()
                            clean()
                        }.buttonStyle(PillButtonStyle(prominent: true))
                    }
                }
            }
        } else if let report = model.report {
            let summary = DiskScanSummary(report, safeBytes: model.safeBytes)
            scanPanel(symbol: summary.symbol, tone: summary.color, title: summary.title, detail: summary.subtitle) {
                FlowLayout(spacing: Theme.Space.s) {
                    Button(tr("Clean")) {
                        model.selectSafe()
                        clean()
                    }
                    .buttonStyle(PillButtonStyle(prominent: true))
                    .disabled(model.safeItems.isEmpty)
                    Button(tr("Scan again")) { model.scan() }.buttonStyle(PillButtonStyle())
                    ThermoTabs(selection: $model.scope, options: DiskModel.Scope.allCases.map { ($0, $0.label) },
                               size: .small, label: tr("Scan scope"))
                }
            }
        } else {
            scanPanel(symbol: "internaldrive.fill", tone: Theme.accent,
                      title: tr("Find space you can free"),
                      detail: model.loadingSaved ? tr("Loading saved results…") : tr("Old AI sessions, model downloads, agent leftovers, build output and caches. Nothing is removed until you choose.")) {
                HStack(spacing: Theme.Space.m) {
                    Button { model.scan() } label: { Label(tr("Scan"), systemImage: "magnifyingglass") }
                        .buttonStyle(PillButtonStyle(prominent: true))
                    if model.loadingSaved { ProgressView().controlSize(.small) }
                }
            }
            if let disk = Self.startupDisk() {
                let usedFraction = min(1, max(0, 1 - Double(disk.free) / Double(disk.total)))
                let low = disk.free < 20_000_000_000 || usedFraction > 0.9
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    Text(tr("%1$@ free of %2$@ on this Mac", ByteFormat.string(disk.free), ByteFormat.string(disk.total)))
                        .font(Theme.secondary.monospacedDigit()).foregroundStyle(low ? Theme.caution : Theme.textSecondary)
                    ProgressView(value: usedFraction)
                        .progressViewStyle(.linear).tint(low ? Theme.caution : Theme.accent).accessibilityHidden(true)
                }
                .padding(.horizontal, Theme.Space.xs)
            }
        }
    }

    private func scanPanel<Actions: View>(symbol: String, tone: Color, title: String, detail: String,
                                          @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            HStack(alignment: .top, spacing: Theme.Space.l) {
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(tone)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(tone.opacity(0.12)))
                    .overlay(Circle().strokeBorder(tone.opacity(0.30), lineWidth: 1))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(title).font(.title2.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text(detail).font(Theme.body).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            actions()
        }
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
    }

    /// Free space as macOS counts it for new files (purgeable space included), and the disk's size.
    static func startupDisk() -> (free: Int64, total: Int64)? {
        guard let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
              let total = v.volumeTotalCapacity, total > 0, let free = v.volumeAvailableCapacityForImportantUsage else { return nil }
        return (free, Int64(total))
    }
}

// MARK: - Category page

enum DiskResultFilter: String, CaseIterable {
    case all = "All results", selected = "Selected", trash = "Move to Trash"
    case permanent = "Permanent removal", unavailable = "Unavailable"

    static func removesPermanently(_ item: CleanItem) -> Bool {
        !(item.commands ?? []).isEmpty || item.runsNativeClean(.auto) || !RemovalMode.auto.trashes(item)
    }

    @MainActor func matches(_ item: CleanItem, model: DiskModel) -> Bool {
        switch self {
        case .all: return true
        case .selected: return model.selectedItem(item) != nil
        case .unavailable: return !model.isEligible(item)
        case .trash: return model.isEligible(item) && !Self.removesPermanently(item)
        case .permanent: return model.isEligible(item) && Self.removesPermanently(item)
        }
    }
}

struct DiskCategoryPage: View {
    @ObservedObject var model: DiskModel
    let category: CleanCategory
    let clean: () -> Void
    var cleanOne: (CleanItem) -> Void = { _ in }
    @State private var search = ""
    @State private var filter: DiskResultFilter = .all
    @State private var open: Set<String> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var items: [CleanItem] {
        if category == .aiSessions && model.sessionRetentionDays == nil { return [] }
        if category == .aiSessions && model.scopeNeedsRefresh(category: category) { return [] }
        var list = (model.report?.items ?? []).filter { $0.category == category && filter.matches($0, model: model) }
        if !search.isEmpty {
            let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
            list = list.filter { ($0.title + " " + $0.detail + " " + ($0.note ?? "") + " " + ($0.blocked ?? "") + " " + $0.paths.joined(separator: " "))
                .localizedCaseInsensitiveContains(q) }
        }
        return list.sorted { $0.bytes > $1.bytes }
    }

    var body: some View {
        let list = items
        VStack(spacing: 0) {
            header.padding(.horizontal, Theme.pagePadding).padding(.top, Theme.pageTop).padding(.bottom, Theme.Space.l)
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if category == .aiSessions {
                    HStack(spacing: Theme.Space.s) {
                        Text(tr("Conversation retention")).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                        Picker(tr("Conversation retention"), selection: Binding(get: { model.sessionRetentionDays ?? -1 }, set: { model.setSessionRetentionDays($0 < 0 ? nil : $0) })) {
                            Text(tr("Keep all conversations")).tag(-1)
                            ForEach(ConversationRetentionPreferences.choices, id: \.self) { days in
                                Text(tr("List conversations older than %1$@ days", String(days))).tag(days)
                            }
                        }.labelsHidden().frame(maxWidth: 280).controlSize(.small)
                        if model.remembersSessionRetention {
                            InfoButton(text: tr("This choice is remembered on this Mac. Conversations are never selected automatically."))
                        }
                        Spacer()
                    }
                    .disabled(model.scanning || model.cleaning)
                }
                if model.loadingSaved { NoticeBanner(text: tr("Loading saved results…"), busy: true) }
                if let why = model.error ?? model.report?.whitelistError {
                    Label(why, systemImage: "exclamationmark.triangle").font(Theme.body).foregroundStyle(Theme.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.report?.cancelled == true {
                    Label(tr("Scan stopped. These are partial results."), systemImage: "pause.circle")
                        .font(Theme.body).foregroundStyle(Theme.caution).frame(maxWidth: .infinity, alignment: .leading)
                } else if model.report?.resultState == .incomplete {
                    Label(tr("Scan incomplete"), systemImage: "exclamationmark.triangle")
                        .font(Theme.body).foregroundStyle(Theme.caution).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, category == .aiSessions || model.loadingSaved || model.error != nil || model.report?.whitelistError != nil
                     || model.report?.cancelled == true || model.report?.resultState == .incomplete ? Theme.Space.m : 0)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    DiskProtectionNotice(model: model)
                    DiskCleanupResult(model: model)
                    AIPickBanner(model: model, category: category)
                    let groups = Dictionary(grouping: list, by: { $0.group ?? "" })
                    if category == .projects && groups.count > 1 {
                        // One block per project folder: its build outputs together, last use shown once.
                        ForEach(groups.keys.sorted { (groups[$0] ?? []).reduce(0) { $0 + $1.bytes } > (groups[$1] ?? []).reduce(0) { $0 + $1.bytes } }, id: \.self) { g in
                            let rows = groups[g] ?? []
                            VStack(alignment: .leading, spacing: Theme.Space.s) {
                                HStack(spacing: Theme.Space.s) {
                                    selectAll(rows, title: FSPath.tilde(g))
                                    if let used = rows.compactMap(\.lastUsed).max() {
                                        Text(tr("last used %1$@", AgeFormat.string(used))).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                                    }
                                    Spacer()
                                    Text(ByteFormat.string(rows.reduce(0) { $0 + $1.bytes })).font(Theme.figure(.row, weight: .medium))
                                        .foregroundStyle(Theme.textSecondary)
                                }
                                .padding(.horizontal, 2).padding(.top, Theme.Space.xs)
                                RowList(items: rows, inset: 50) { card($0) }
                            }
                        }
                    } else if !list.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Space.s) {
                            HStack {
                                selectAll(list, title: category.title)
                                Spacer()
                                Text(trCount(list.count, "%1$@ item", "%1$@ items")).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                            }
                            .padding(.horizontal, 2)
                            RowList(items: list, inset: 50) { card($0) }
                        }
                    }
                    if list.isEmpty { emptyState }
                }
                .padding(.horizontal, Theme.pagePadding).padding(.bottom, Theme.Space.xl)
            }
            footer(list)
        }
        .onAppear { model.loadSaved(category: category) }
    }

    /// What the list area says when there is nothing to tick.
    @ViewBuilder var emptyState: some View {
        if category == .aiSessions && model.sessionRetentionDays == nil {
            EmptyState(symbol: "bubble.left.and.text.bubble.right", title: tr("All conversations are kept. Choose an age, then scan to review old sessions."))
        } else if model.scanning {
            SkeletonList(rows: 5)
        } else if model.report == nil || model.scopeNeedsRefresh(category: category) {
            categoryScanPrompt(title: tr("Find space you can free"), action: tr("Scan"))
        } else if filter != .all || !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // The search hid every row: say so. A stopped or incomplete scan already has its banner above the list.
            VStack(spacing: Theme.Space.s) {
                EmptyState(symbol: "line.3.horizontal.decrease.circle", title: tr("No matching items"))
                Button(tr("Clear filters")) { search = ""; filter = .all }.buttonStyle(PillButtonStyle())
            }.frame(maxWidth: .infinity)
        } else if model.report?.cancelled == true {
            categoryScanPrompt(title: tr("Scan stopped. These are partial results."), action: tr("Scan again"))
        } else if model.report?.resultState == .incomplete {
            categoryScanPrompt(title: tr("Scan incomplete"), action: tr("Scan again"),
                               detail: tr("Some locations or sizes could not be checked. Review the available results or scan again."))
        } else {
            EmptyState(symbol: "checkmark.circle",
                       title: category == .aiSessions ? tr("No conversations are eligible. Recent, active or unverified data are kept.") : tr("Nothing here."))
        }
    }

    private func categoryScanPrompt(title: String, action: String, detail: String? = nil) -> some View {
        HStack(alignment: .center, spacing: Theme.Space.m) {
            Image(systemName: DiskStyle.icon(category))
                .font(.system(size: 21, weight: .medium)).foregroundStyle(DiskStyle.tint(category))
                .frame(width: 40, height: 40).background(DiskStyle.tint(category).opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(title).font(Theme.heading).foregroundStyle(Theme.textPrimary)
                if let detail { Text(detail).font(Theme.secondary).foregroundStyle(Theme.textSecondary) }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.Space.xs)
            Button(action) { model.scan(category: category) }
                .buttonStyle(PillButtonStyle(prominent: true))
        }
        .padding(Theme.Space.l).glass()
    }

    /// Ticks every item of `rows` that can be cleaned, or clears them all when they already are.
    func selectAll(_ rows: [CleanItem], title: String? = nil) -> some View {
        let pickable = rows.filter { $0.bulkSelectable && $0.safety != .risky && model.isEligible($0) }
        return SelectAllButton(title: title, available: pickable.count,
                               selected: pickable.filter { model.selected.contains($0.id) }.count,
                               selectAll: {
                                   for i in pickable where !model.selected.contains(i.id) { model.toggle(i) }
                               },
                               clear: { model.selected.subtract(pickable.map(\.id)) })
            .disabled(model.cleaning)
    }

    var header: some View {
        let selected = model.selectedItems.filter { $0.category == category }
        return PageHeader(title: category.title,
                          // "· 0 B selected" says nothing; the selection appears once there is one.
                          subtitle: selected.isEmpty
                            ? model.report.map { DiskStyle.categoryStatus($0, category) } ?? tr("Not scanned yet")
                            : tr("%1$@ · %2$@ selected", model.report.map { DiskStyle.categoryStatus($0, category) } ?? ByteFormat.string(0),
                                 ByteFormat.string(selected.reduce(0) { $0 + $1.bytes }))) {
            CleanupProtectionsButton(disk: model, compact: true)
        } below: {
            HStack(spacing: Theme.Space.s) {
                SearchField(text: $search, prompt: tr("Search names or paths"))
                Picker(tr("Filter results"), selection: $filter) {
                    ForEach(DiskResultFilter.allCases, id: \.self) { Text(tr($0.rawValue)).tag($0) }
                }.labelsHidden().fixedSize().accessibilityIdentifier("disk-result-filter")
            }
        }
    }

    func toggleOpen(_ id: String) {
        withAnimation(Theme.standard.unlessReduced(reduceMotion)) {
            if open.contains(id) { open.remove(id) } else { open.insert(id) }
        }
    }

    func card(_ i: CleanItem) -> some View {
        let eligible = model.isEligible(i)
        let ticked = eligible && model.selected.contains(i.id)
        let expanded = open.contains(i.id)
        let (tag, tagColor) = DiskStyle.safety(i.safety, info: i.paths.isEmpty && (i.commands ?? []).isEmpty)
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.m) {
                SelectToggle(selected: ticked, locked: !eligible, label: tr("Select %1$@", i.title)) { model.toggle(i) }
                    .disabled(model.cleaning)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(i.title).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1).help(i.title)
                        StatusTag(text: i.blocked == nil ? tag : tr("Unavailable"), color: i.blocked == nil ? tagColor : Theme.caution)
                    }
                    if eligible {
                        Label(tr(DiskResultFilter.removesPermanently(i) ? "Permanent removal" : "Move to Trash"),
                              systemImage: DiskResultFilter.removesPermanently(i) ? "exclamationmark.circle" : "trash")
                            .font(Theme.caption).foregroundStyle(DiskResultFilter.removesPermanently(i) ? Theme.caution : Theme.textSecondary)
                    }
                    Text(i.blocked ?? [i.detail, i.lastUsed.map { AgeFormat.string($0) }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(Theme.caption).foregroundStyle(i.blocked != nil ? Theme.caution : Theme.textTertiary).lineLimit(i.blocked == nil ? 1 : 2).truncationMode(.middle).help(i.blocked ?? i.detail)
                    if let ai = model.aiVerdicts[i.id] {
                        let (label, color) = AskAIPanel.verdict(ai.verdict)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Label(label, systemImage: "sparkles").font(Theme.caption.weight(.semibold)).foregroundStyle(color)
                            Text(ai.reason).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                        }
                        .help(ai.reason)
                        .accessibilityElement(children: .combine)
                    }
                }
                Spacer(minLength: Theme.Space.m)
                Text(ByteFormat.string(model.selectedItem(i)?.bytes ?? i.bytes))
                    .font(Theme.figure(.row)).foregroundStyle(Theme.textPrimary).contentTransition(.numericText())
                if eligible {
                    Button { cleanOne(i) } label: { Image(systemName: "trash") }
                        .buttonStyle(.plain).foregroundStyle(Theme.textTertiary).disabled(model.cleaning)
                        .help(tr("Clean this item")).accessibilityLabel(tr("Clean %1$@", i.title))
                }
                Button { toggleOpen(i.id) } label: { DisclosureChevron(expanded: expanded) }
                    .buttonStyle(.plain).accessibilityLabel(tr("Details for %1$@", i.title))
                    .accessibilityValue(expanded ? tr("Expanded") : tr("Collapsed"))
            }
            .contentShape(Rectangle())
            .onTapGesture { toggleOpen(i.id) }
            if expanded {
                DiskItemDetail(model: model, item: i)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, Theme.Space.m + 2).padding(.vertical, Theme.Space.s + 2)
        .background(ticked ? Theme.accent.opacity(0.07) : .clear)
        .hoverHighlight()
        .animation(Theme.quick.unlessReduced(reduceMotion), value: ticked)
        .contextMenu {
            Button(tr("Clean this item")) { cleanOne(i) }.disabled(!eligible || model.cleaning)
            Button(tr("Show in Finder")) { model.reveal(i) }.disabled(i.paths.isEmpty)
            Button(tr("Always keep")) { model.alwaysKeep(i) }
                .disabled((i.paths.isEmpty && (i.commandScope ?? []).isEmpty) || i.blocked == tr(Whitelist.reason) || model.cleaning || model.scanning)
            Button(tr("Copy ID")) {guard model.acceptsWork else{return};NSPasteboard.general.clearContents(); NSPasteboard.general.setString(i.id, forType: .string) }
        }
    }

    /// The Clean button acts on every ticked item, across categories; say so when some are on other pages.
    static func selectionText(total: Int, here: Int) -> String {
        here == total ? trCount(total, "%1$@ item selected", "%1$@ items selected")
                      : tr("%1$@ selected in all · %2$@ on this page", "\(total)", "\(here)")
    }

    func footer(_ visible: [CleanItem]) -> some View {
        let chosen = model.selectedItems
        let visibleIDs = Set(visible.map(\.id))
        let hidden = chosen.filter { !visibleIDs.contains($0.id) }
        let safe = visible.filter { $0.automaticallySelected && model.isEligible($0) }
        return VStack(alignment: .leading, spacing: 0) {
            if !hidden.isEmpty {
                HStack {
                    Label(tr("%1$@ selected outside this view", String(hidden.count)), systemImage: "line.3.horizontal.decrease.circle")
                        .font(Theme.secondary).foregroundStyle(Theme.caution)
                    Spacer()
                    Button(tr("Deselect hidden")) { model.selected.subtract(hidden.map(\.id)) }
                        .buttonStyle(.borderless).disabled(model.cleaning)
                }.padding(.horizontal, Theme.pagePadding).padding(.vertical, Theme.Space.xs)
            }
            ActionBar {
                if model.scanning {
                    ProgressView().controlSize(.small)
                    Button(model.stopping ? tr("stopping…") : tr("Stop")) { model.stop() }
                        .buttonStyle(PillButtonStyle()).disabled(model.stopping)
                } else {
                    selectAll(visible)
                    Button(tr("Safe")) { model.selectVisibleSafe(visibleIDs) }
                        .buttonStyle(PillButtonStyle()).controlSize(.small)
                        .help(tr("Select safe results shown here")).disabled(safe.isEmpty || model.cleaning)
                    AIPickButton(model: model, category: category, visibleIDs: visibleIDs)
                }
                Spacer(minLength: Theme.Space.xs)
                Text(trCount(chosen.count, "%1$@ item selected", "%1$@ items selected"))
                    .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                Button(chosen.isEmpty ? tr("Review selection…") : tr("Review %1$@…", ByteFormat.string(chosen.reduce(0) { $0 + $1.bytes })), action: clean)
                    .buttonStyle(PillButtonStyle(prominent: true)).disabled(chosen.isEmpty || model.cleaning)
            }
        }
    }
}

enum FSPath {
    static func tilde(_ p: String) -> String { FS.tilde(p) }
}

/// Inside an expanded card: why it can go, and every session or path.
struct DiskItemDetail: View {
    @ObservedObject var model: DiskModel
    let item: CleanItem

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if item.sizeIncomplete == true {
                Text(tr("Size is a lower bound; the large-tree scan was limited. Use an exact scan for a complete measurement."))
                    .font(Theme.caption).foregroundStyle(Theme.caution).fixedSize(horizontal: false, vertical: true)
            } else if item.estimatedSize == true {
                Text(tr("Allocated size estimate; shared blocks may not be reclaimed."))
                    .font(Theme.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
            if let kept = item.whitelisted {
                Text(tr("%1$@ whitelisted paths kept", String(kept.count))).font(Theme.caption).foregroundStyle(Theme.textTertiary)
            }
            if let n = item.note { Text(n).font(Theme.secondary).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true) }
            if item.developmentDependency {
                Text(tr("Kept by default: development may need these files again. Archive them only when the environment or project is inactive."))
                    .font(Theme.secondary).foregroundStyle(Theme.caution).fixedSize(horizontal: false, vertical: true)
            }
            if let scope = item.commandScope, !scope.isEmpty {
                Text(tr("Tool-managed locations")).font(Theme.label).foregroundStyle(Theme.textTertiary)
                ForEach(scope, id: \.self) { path in
                    HStack(alignment: .top, spacing: Theme.Space.s) {
                        Text(FSPath.tilde(path)).font(Theme.mono).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button { model.alwaysKeep(item, paths: [path]) } label: { Image(systemName: "shield.lefthalf.filled") }
                            .buttonStyle(.plain).foregroundStyle(Theme.textTertiary).help(tr("Always keep"))
                            .accessibilityLabel(tr("Always keep %1$@", FSPath.tilde(path)))
                            .disabled(model.cleaning || model.scanning || item.whitelisted?.contains(path) == true)
                    }
                }
            }
            if let h = item.hint { Text(tr("Run: %1$@", h)).font(Theme.mono).foregroundStyle(Theme.textPrimary).textSelection(.enabled) }
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "info.circle").font(.system(size: 10)).accessibilityHidden(true)
                Text(safetyText).fixedSize(horizontal: false, vertical: true)
            }
            .font(Theme.caption).foregroundStyle(Theme.textTertiary)
            if item.safety != .safe, !item.paths.isEmpty {
                AskAIPanel(scope:model.explanationWork) { Self.question(item) }
            }
            if let parts = item.parts, parts.count > 1 {
                let ticked = parts.filter { model.isTicked($0, of: item) }.count
                HStack {
                    SelectAllButton(title: trCount(parts.count, "%1$@ session", "%1$@ sessions"), available: parts.count, selected: ticked,
                                    selectAll: { model.excluded[item.id] = nil; if !model.selected.contains(item.id) { model.toggle(item) } },
                                    clear: { model.selected.remove(item.id); model.excluded[item.id] = nil })
                        .disabled(model.cleaning || !model.isEligible(item))
                    Spacer()
                }
                .padding(.top, Theme.Space.xs)
                // Long lists (a project with 1 600 sessions) stay scrollable inside the card.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(parts) { p in
                            let on = model.isTicked(p, of: item)
                            HStack(spacing: Theme.Space.s) {
                                SelectToggle(selected: on, label: tr("Select %1$@", p.title)) { model.toggle(p, of: item) }
                                    .disabled(model.cleaning || !model.isEligible(item))
                                Text(p.title).font(Theme.secondary).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                Spacer()
                                if let d = p.lastUsed { Text(AgeFormat.string(d)).font(Theme.caption).foregroundStyle(Theme.textTertiary) }
                                Text(ByteFormat.string(p.bytes)).font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                                    .frame(width: 70, alignment: .trailing)
                            }
                            .padding(.vertical, 2)
                            .contextMenu { Button(tr("Always keep")) { model.alwaysKeep(item, paths: p.paths) }.disabled(model.cleaning || model.scanning) }
                        }
                    }
                }
                .frame(maxHeight: 260)
            } else if !item.paths.isEmpty {
                ForEach(item.paths.prefix(12), id: \.self) { p in
                    HStack {
                        Text(FSPath.tilde(p)).font(Theme.mono).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                        Button {guard model.acceptsWork else{return};NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:p)])} label: {
                            Image(systemName: "magnifyingglass")
                        }.buttonStyle(.borderless).foregroundStyle(Theme.textTertiary).help(tr("Show in Finder"))
                    }
                    .contextMenu { Button(tr("Always keep")) { model.alwaysKeep(item, paths: [p]) }.disabled(model.cleaning || model.scanning) }
                }
                if item.paths.count > 12 {
                    Text(tr("… and %1$@ more", String(item.paths.count - 12))).font(Theme.caption).foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .padding(.leading, 36)
    }

    static func question(_ i: CleanItem) -> LocalAIQuestion {
        let single = i.paths.count == 1 ? i.paths[0] : nil
        return LocalAIQuestion(title: i.title, path: single, bytes: i.bytes, modified: i.lastUsed,
                               note: i.note ?? (i.detail.isEmpty ? nil : i.detail),
                               children: single.map { LocalAIQuestion.names(in: $0) } ?? i.paths, blocked: i.blocked)
    }

    var safetyText: String {
        if !(item.commands ?? []).isEmpty { return tr("Tool-managed items are removed permanently; they do not go to the Trash.") }
        switch item.safety {
        case .safe: return tr("Safe: this is regenerated automatically (caches, logs, build output). It is deleted, not moved to the Trash.")
        case .review: return tr("Your data, probably no longer needed. It goes to the Trash, so you can still get it back.")
        case .risky: return tr("Could lose work (for example uncommitted changes). Only removed when you tick it yourself.")
        }
    }
}
