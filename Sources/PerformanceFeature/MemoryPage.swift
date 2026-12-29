import ThermoUI
import AppKit
import Charts
import CleanKit
import SwiftUI
import ThermoL10n

struct MemoryPage: View {
    @ObservedObject var model: MemoryModel
    @EnvironmentObject private var pulse: SystemPulse
    @Environment(\.performanceNavigation) private var navigation
    @Environment(\.performanceOperations) private var operations
    let open: (PerformanceDestination) -> Void
    @State private var hours = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var expanded: Set<String> = {
        // Offscreen review can open a named program without invoking any process action.
        let args = CommandLine.arguments
        guard args.contains("--main"), let i = args.firstIndex(of: "--inspect-memory"), i + 1 < args.count else { return [] }
        let name = args[i + 1].lowercased()
        return ["program:cmd:" + name, "program:app:" + name]
    }()
    /// The lists below the summary, one at a time: stacking them made the page a wall.
    enum Section: String, Hashable { case programs, growth, tools, trend }
    @State var comparison: MemoryReview?
    @State var growthMinutes = 30
    @State private var showBreakdown = false
    @State var section: Section = {
        // Offscreen review: `--memory-tab tools|trend` opens that list.
        let args = CommandLine.arguments
        guard args.contains("--main"), let i = args.firstIndex(of: "--memory-tab"), i + 1 < args.count else { return .programs }
        return Section(rawValue: args[i + 1]) ?? .programs
    }()
    @StateObject private var tools = ToolProcessesModel()
    @State private var confirming: MachinePulse.Hog?
    @State private var restartTarget: MachinePulse.Hog?
    @State private var showAll = false
    @State var search: String = {
        // Offscreen review: `--inspect-memory NAME` also searches for it, so a small program is in frame.
        let args = CommandLine.arguments
        guard args.contains("--main"), args.contains("--offscreen"), let i = args.firstIndex(of: "--inspect-memory"), i + 1 < args.count else { return "" }
        return args[i + 1]
    }()
    @State private var expandedContexts: Set<String> = []
    @State private var sortByResident = false
    /// One process picked by hand, waiting for its confirmation.
    @State private var stopping: SystemPulse.SingleStop?
    /// Every process of one command-line program, waiting for its confirmation.
    @State private var stoppingProgram: SystemPulse.ProgramStop?
    /// One on-demand system service, waiting for its confirmation.
    @State private var restartingService: SystemPulse.ServiceStop?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                header.padding(.bottom, Theme.Space.s)
                ClaudeNapCard()
                if let b = model.breakdown {
                    if b.swapBlocked { swapBlockedBanner(b) }
                    pressureReview(b)
                    DisclosureGroup(isExpanded: $showBreakdown) {
                        breakdownCard(b).padding(.top, 8)
                    } label: {
                        Text(tr("Memory breakdown") + "   ·   " + MemoryFormat.string(bytes: b.used) + " / " + MemoryFormat.string(bytes: b.total))
                            .font(Theme.rowTitle)
                    }
                } else if model.sampled == nil {
                    SkeletonList(rows: 3)
                }
                if model.sampled != nil {
                    MemoryReliefCard(programs: model.programs, quit: { confirming = $0 }, restart: { restartTarget = $0 },
                                     inspect: { name in
                                         search = name; section = .programs
                                         expanded.formUnion(["program:cmd:" + name.lowercased(), "program:app:" + name.lowercased()])
                                     }, acted: resample, tools: tools, showTools: { section = .tools })
                    actionNotices
                    ThermoTabs(selection: $section, options: sectionOptions, size: .navigation, label: tr("Show"))
                    switch section {
                    case .programs: programsCard
                    case .growth: growthReview
                    case .tools: ToolProcessesCard(model: tools, acted: resample)
                    case .trend:
                        if !model.suspects.isEmpty { suspectsCard }
                        trendCard
                    }
                } else {
                    SkeletonList(rows: 6)
                }
            }
            .pageColumn().padding(.top, Theme.pageTop).padding(.bottom, Theme.Space.xxl)
        }
        .onReceive(model.$inspect) { name in
            guard let name else { return }
            search = name; section = .programs
            expanded.formUnion(["program:cmd:" + name.lowercased(), "program:app:" + name.lowercased()])
            DispatchQueue.main.async { model.inspect = nil }
        }
        .samplingWhileVisible { owner, active in
            model.setVisible(active, owner: owner)
            // The live pulse is not held: nothing here shows it, and an action takes its own reading.
            if active { tools.refresh() }
        }
        .sheet(item: $confirming) { h in
            ConfirmSheet(title: h.app != nil ? tr("Quit %1$@?", h.name) : tr("End %1$@?", h.name),
                         summary: h.app != nil ? tr("The app is asked to quit, the same as ⌘Q; it can save your work first.")
                                                     : tr("The process is asked to stop (SIGTERM). Unsaved work in it may be lost."),
                         destructive: h.app == nil, heading: tr("What will run"),
                         lines: h.app != nil ? [tr("quit %1$@", h.app!)] : h.pids.map { "kill -TERM \($0)" },
                         footnote: tr("System processes and Thermo itself are not ended here."),
                         confirmTitle: h.app != nil ? tr("Quit") : tr("End"),
                         confirm: { confirming = nil; pulse.quit(h); resample() }, cancel: { confirming = nil })
        }
        .sheet(item: $stopping) { s in
            ConfirmSheet(title: s.force ? tr("Force end %1$@ (PID %2$@)?", s.name, String(s.identity.pid))
                                        : tr("End %1$@ (PID %2$@)?", s.name, String(s.identity.pid)),
                         summary: stopSummary(s), destructive: true, heading: tr("What will run"),
                         lines: ["kill -\(s.force ? "KILL" : "TERM") \(s.identity.pid)" + (s.folder.map { "   # " + $0 } ?? "")],
                         footnote: s.agentSession ? tr("Only this one process is ended. Freeing memory in one click never ends AI agent sessions.")
                                                  : tr("System processes and Thermo itself are not ended here."),
                         confirmTitle: s.force ? tr("Force end") : tr("End"),
                         confirm: { stopping = nil; pulse.end(s); resample() }, cancel: { stopping = nil })
        }
        .sheet(isPresented: $tools.confirmingRescue) {
            let targets = tools.groups.filter { !$0.rescueCopies.isEmpty }
            ConfirmSheet(title: tr("End %1$@ left-behind tool processes?", String(tools.rescueProcesses)),
                         summary: ToolProcessesText.rescueSummary, destructive: true, heading: tr("What will run"),
                         lines: ToolProcesses.summary(targets).map { "kill -TERM  \($0.name) ×\($0.rescueCopies)  # \(MemoryFormat.string(kibibytes: $0.rescueKB)) · \(ToolProcessesText.host($0))" },
                         footnote: ToolProcessesText.rescueFootnote, confirmTitle: tr("End them"),
                         confirm: {
                             tools.confirmingRescue = false
                             guard let operation = operations.begin() else { tools.feedback = tr("This feature is switched off."); return }
                             tools.end(ToolProcesses.rescueIdentities(targets), rescueOnly: true, subject: "rescue") { operations.end(operation); resample() }
                         }, cancel: { tools.confirmingRescue = false })
        }
        .sheet(item: $stoppingProgram) { s in
            ConfirmSheet(title: s.starterExitedOnly ? tr("End %1$@ %2$@ processes whose starter has exited?", String(s.identities.count), s.name)
                                                    : tr("End all %1$@ %2$@ processes?", String(s.identities.count), s.name),
                         summary: MachinePulse.sentences(
                            tr("Each process is asked to stop (SIGTERM). Unsaved work in them may be lost; a program that needs one again starts a new copy."),
                            s.leftAlone == 0 ? "" : s.starterExitedOnly ? tr("The other %1$@ %2$@ processes are left running.", String(s.leftAlone), s.name)
                                : tr("%1$@ more are protected or AI agent sessions and are left running.", String(s.leftAlone))),
                         destructive: true, heading: tr("What will run"),
                         lines: s.rows.map { row in
                             "kill -TERM " + row.identities.map { String($0.pid) }.joined(separator: " ") + (row.project.map { "   # " + $0 } ?? "")
                         },
                         footnote: tr("System processes and Thermo itself are not ended here."),
                         confirmTitle: s.starterExitedOnly ? tr("End") : tr("End all"),
                         confirm: { stoppingProgram = nil; pulse.endAll(s); resample() }, cancel: { stoppingProgram = nil })
        }
        .sheet(item: $restartingService) { s in
            ConfirmSheet(title: tr("Restart %1$@ (PID %2$@)?", s.name, String(s.identity.pid)),
                         summary: MachinePulse.sentences(
                            tr("This is a system service that macOS starts on demand. It is asked to stop (SIGTERM); if it is still running after 3 seconds it is forced (SIGKILL). macOS starts it again the next time it is needed, and the memory it piled up is given back."),
                            tr("Whatever is using it at this moment is interrupted.")),
                         destructive: true, heading: tr("What will run"),
                         lines: ["kill -TERM \(s.identity.pid)", "kill -KILL \(s.identity.pid)   # " + tr("only if it is still running after 3 seconds")],
                         footnote: tr("Offered only for on-demand XPC services inside system frameworks that run as you. Other system processes are never stopped."),
                         confirmTitle: tr("Restart"),
                         confirm: { restartingService = nil; pulse.restartService(s); resample() }, cancel: { restartingService = nil })
        }
        .sheet(item: $restartTarget) { h in
            ConfirmSheet(title: tr("Restart %1$@?", h.name),
                         summary: MachinePulse.sentences(tr("It is asked to quit, the same as ⌘Q (it can save first), then opened again. Thermo then checks whether its memory use decreased."),
                                                         MachinePulse.restartNote(BrowserSession.windows(for: h.name))),
                         destructive: BrowserSession.windows(for: h.name) == .unknown, heading: tr("What will run"),
                         lines: [tr("quit %1$@", h.app ?? h.name), tr("open %1$@", h.app ?? h.name)]
                            + (BrowserSession.windows(for: h.name) == .thermoReopensTabs ? [tr("save its tabs, then open them again")] : []),
                         footnote: tr("If it is still running after a minute (for example asking to save), Thermo stops and does not reopen it."),
                         confirmTitle: tr("Restart"),
                         confirm: { restartTarget = nil; pulse.restart(h); resample() }, cancel: { restartTarget = nil })
        }
    }

    func resample() {
        if comparison == nil, let b = model.breakdown {
            comparison = MemoryReview(reading: b, activity: model.activity)
        }
        for delay in [2.0, 8.0, 20.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { model.sample() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { tools.refresh() }
    }

    /// Each tab says what is behind it, so nothing needs opening just to find out it is empty.
    var sectionOptions: [(Section, String)] {
        let toolRows = ToolProcesses.summary(tools.groups).count
        return [(.programs, tr("Programs")), (.growth, tr("Growth")),
                (.tools, toolRows == 0 ? tr("AI tool processes") : tr("AI tool processes (%1$@)", String(toolRows))),
                (.trend, model.suspects.isEmpty ? tr("Trend") : tr("Trend (%1$@ growing)", String(model.suspects.count)))]
    }

    // MARK: Header

    var header: some View {
        PageHeader(title: tr("Memory"), subtitle: model.breakdown == nil ? (model.sampled == nil ? tr("Reading memory…") : tr("Unavailable")) : tr("Pressure, swap in use, and what holds the most"))
    }

    func swapBlockedBanner(_ b: MemoryBreakdown) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "externaldrive.fill.badge.exclamationmark").foregroundStyle(Theme.danger).font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("Limited disk space for swap")).font(Theme.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                Text(tr("Only %1$@ of disk capacity is available to swap. This may restrict memory management; free space, then check again.",
                        ByteFormat.string(b.diskAvailable ?? b.diskFree ?? 0)))
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if navigation.canOpenStorage {
                Button(tr("Free disk space")) { open(.storage) }.buttonStyle(PillButtonStyle(prominent: true, color: Theme.danger))
            }
        }
        .padding(14).glass()
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.danger.opacity(0.45)))
    }

    // MARK: Breakdown

    struct Slice: Identifiable { let id: String; let title: String; let bytes: UInt64; let color: Color; let help: String }

    func slices(_ b: MemoryBreakdown) -> [Slice] {
        [Slice(id: "app", title: tr("Apps"), bytes: b.app, color: Theme.accent, help: tr("Memory programs asked for and still hold.")),
         Slice(id: "wired", title: tr("Wired"), bytes: b.wired, color: Color(red: 1.0, green: 0.62, blue: 0.32), help: tr("macOS itself and drivers; never compressed or moved to the disk.")),
         Slice(id: "compressed", title: tr("Compressed"), bytes: b.compressed, color: Color(red: 0.70, green: 0.52, blue: 1.0),
               help: tr("%1$@ of memory squeezed into this space, instead of going to the disk.", MemoryFormat.string(bytes: b.compressedHolds))),
         Slice(id: "cached", title: tr("Cached files"), bytes: b.cached, color: Color(red: 0.35, green: 0.80, blue: 0.78), help: tr("Copies of files kept in spare memory; handed back the moment a program needs it.")),
         Slice(id: "free", title: tr("Free"), bytes: b.free, color: Color.white.opacity(0.28), help: tr("Not used at all."))]
    }

    func breakdownCard(_ b: MemoryBreakdown) -> some View {
        let parts = slices(b)
        let sum = Double(max(1, parts.reduce(0) { $0 + $1.bytes }))
        let pressureColor = b.pressure == .unknown ? Theme.textSecondary : b.pressure == .normal ? Theme.good : b.pressure == .warning ? Theme.caution : Theme.danger
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: Theme.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(MemoryFormat.string(bytes: b.used)).font(Theme.figure(points: 44)).foregroundStyle(Theme.textPrimary)
                        .contentTransition(.numericText()).lineLimit(1).minimumScaleFactor(0.8)
                    Text(tr("used of %1$@", MemoryFormat.string(bytes: b.total))).font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: Theme.Space.s)
                StatusTag(text: tr("Pressure: %1$@", MachinePulse.memoryName(b.pressure)), color: pressureColor)
            }
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(parts) { s in
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(s.color)
                            .frame(width: max(0, (g.size.width - 8) * CGFloat(Double(s.bytes) / sum)))
                            .help("\(s.title) \(MemoryFormat.string(bytes: s.bytes)): \(s.help)")
                    }
                }
            }
            .frame(height: 12).clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous)).accessibilityHidden(true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), alignment: .leading)], alignment: .leading, spacing: 12) {
                ForEach(parts) { s in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 2).fill(s.color).frame(width: 8, height: 8)
                            Text(s.title).font(Theme.label).foregroundStyle(Theme.textSecondary)
                        }
                        Text(MemoryFormat.string(bytes: s.bytes)).font(Theme.figure(.row, weight: .medium)).foregroundStyle(Theme.textPrimary)
                            .contentTransition(.numericText())
                    }
                    .help(s.help)
                    .accessibilityElement(children: .combine)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Image(systemName: "externaldrive").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.caution)
                        Text(tr("Swap on the disk")).font(Theme.label).foregroundStyle(Theme.textTertiary)
                        InfoButton(text: swapExplanation(b), title: tr("What swap is"))
                    }
                    Text(b.swapReadable == false ? "—" : b.swapFiles > 0 ? tr("%1$@ of %2$@", MemoryFormat.string(bytes: b.swapUsed), MemoryFormat.string(bytes: b.swapFiles)) : tr("none"))
                        .font(Theme.figure(.row, weight: .medium)).foregroundStyle(b.swapUsed >= 4 << 30 ? Theme.caution : Theme.textPrimary)
                }
                .accessibilityElement(children: .combine)
            }
            Group {
                if let activity = model.activity {
                    Text(tr("Current swap activity: read %1$@/s · write %2$@/s",
                            MemoryFormat.string(mebibytes: activity.swapReadBytesPerSecond / 1_048_576),
                            MemoryFormat.string(mebibytes: activity.swapWriteBytesPerSecond / 1_048_576)))
                } else {
                    Text(tr("Current swap activity: waiting for comparable readings"))
                }
            }
            .font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
            .padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        }
        .padding(18).glass()
    }

    // MARK: Trend

    var trendRecords: [PulseRecord] {
        let since = Date().addingTimeInterval(-Double(hours) * 3600)
        return model.day.filter { $0.t >= since }
    }

    var trendCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("Memory and swap")).font(Theme.sectionTitle).foregroundStyle(Theme.textSecondary)
                InfoButton(text: tr("Shaded: memory pressure was high. Dashed line: installed memory."))
                Spacer()
                ThermoTabs(selection: $hours, options: [(1, "1h"), (6, "6h"), (24, "24h")], size: .small, label: tr("Time span"))
            }
            let records = trendRecords
            if records.count >= 2 {
                Chart {
                    ForEach(records, id: \.t) { r in
                        if let used = r.usedMB {
                            AreaMark(x: .value("t", r.t), y: .value("GiB", Double(used) / 1024), series: .value("k", "used"))
                                .foregroundStyle(LinearGradient(colors: [Theme.accent.opacity(0.28), Theme.accent.opacity(0)],
                                                                startPoint: .top, endPoint: .bottom))
                                .interpolationMethod(.monotone)
                            LineMark(x: .value("t", r.t), y: .value("GiB", Double(used) / 1024), series: .value("k", "used"))
                                .foregroundStyle(by: .value("k", tr("Memory used")))
                                .interpolationMethod(.monotone)
                        }
                        LineMark(x: .value("t", r.t), y: .value("GiB", Double(r.swapUsedMB) / 1024), series: .value("k", "swap"))
                            .foregroundStyle(by: .value("k", tr("Swap")))
                            .interpolationMethod(.monotone)
                        if r.memory.isHigh {
                            RuleMark(x: .value("t", r.t)).foregroundStyle(r.memory == .critical ? Color.red.opacity(0.25) : Color.orange.opacity(0.18))
                        }
                    }
                    if let b = model.breakdown {
                        RuleMark(y: .value("GiB", Double(b.total) / 1_073_741_824)).foregroundStyle(Theme.textTertiary)
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                }
                .chartForegroundStyleScale([tr("Memory used"): Theme.accent, tr("Swap"): Theme.caution])
                .chartLegend(position: .top, alignment: .trailing)
                .chartYAxis { AxisMarks { v in
                    AxisGridLine().foregroundStyle(Theme.hairline)
                    AxisValueLabel { if let d = v.as(Double.self) { Text("\(Int(d)) GiB").foregroundStyle(Theme.textTertiary) } }
                } }
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisValueLabel(format: .dateTime.hour().minute()).foregroundStyle(Theme.textTertiary)
                } }
                .frame(height: 160)
            } else {
                EmptyState(symbol: "chart.xyaxis.line", title: tr("Thermo records memory once a minute; the chart fills in as it does."))
                    .padding(.vertical, -24)
            }
        }
        .padding(16).glass()
    }

    // MARK: Suspects

    var suspectsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(tr("Programs growing in memory"), systemImage: "chart.line.uptrend.xyaxis")
                .font(Theme.sectionTitle).foregroundStyle(Theme.caution)
            ForEach(model.suspects) { s in
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                        Text(s.text).font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Text(MemoryFormat.string(kibibytes: s.memoryKB)).font(Theme.figure(.row)).foregroundStyle(Theme.textPrimary)
                    Button(tr("Inspect")) { expanded.insert(s.id); search = s.name; section = .programs }.buttonStyle(PillButtonStyle()).controlSize(.small)
                }
            }
        }
        .padding(16).glass()
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.caution.opacity(0.3)))
    }

    // MARK: Programs

    static func visiblePrograms(_ programs: [MemoryProgram], query: String, byResident: Bool) -> [MemoryProgram] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let numeric = !query.isEmpty && query.allSatisfy(\.isNumber)
        let matches = programs.filter { program in
            query.isEmpty || program.name.localizedCaseInsensitiveContains(query)
                || program.projects.contains { $0.localizedCaseInsensitiveContains(query) }
                || (numeric && program.contexts.contains { $0.pids.contains { String($0).contains(query) } })
        }
        var ranked: [(program: MemoryProgram, size: Int)] = []
        ranked.reserveCapacity(matches.count)
        for program in matches {
            let size: Int
            if byResident {
                size = program.residentKB ?? -1
            } else {
                switch program.memoryMetric {
                case .unavailable, .mixed: size = -1
                default: size = program.memoryKB
                }
            }
            ranked.append((program, size))
        }
        ranked.sort { a, b in
            a.size == b.size ? a.program.id < b.program.id : a.size > b.size
        }
        return ranked.map { $0.program }
    }

    var programsCard: some View {
        let visible = Self.visiblePrograms(model.programs, query: search, byResident: sortByResident)
        let list = showAll ? visible : Array(visible.prefix(15))
        let top = Double(max(1, visible.map { sortByResident ? $0.residentKB ?? 0 : ($0.memoryMetric == .mixed || $0.memoryMetric == .unavailable ? 0 : $0.memoryKB) }.max() ?? 1))
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: tr("Programs by memory")) {
                HStack(spacing: Theme.Space.xs) {
                    if let sampled = model.sampled {
                        Text(sampled, style: .time).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                    }
                    // The column is easy to read as RAM or swap; what it is stays one click away.
                    InfoButton(text: tr("Memory footprint is Activity Monitor's Memory column: what a program is charged for, compressed memory included, some of which may be in swap. Adding programs up gives neither the used memory above nor the swap size; resident memory counts shared pages and cannot be subtracted from footprint to get swap. A footprint far above resident memory still means most of it has been compressed or moved to swap."),
                               title: tr("Memory footprint"))
                }
            }
            HStack(spacing: 10) {
                SearchField(text: $search, prompt: tr("Search programs, projects or PID"))
                ThermoTabs(selection: $sortByResident, options: [(false, tr("Memory footprint")), (true, tr("Resident memory"))],
                           size: .small, label: tr("Sort by"))
            }
            if !model.inventoryAvailable {
                HStack {
                    Text(tr("Process readings unavailable. Try refreshing.")).font(Theme.caption).foregroundStyle(Theme.caution)
                    Button(tr("Refresh")) { model.sample() }.buttonStyle(PillButtonStyle()).controlSize(.small)
                }
            } else if visible.isEmpty, !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack {
                    Text(tr("No matching items")).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    Button(tr("Clear")) { search = "" }.buttonStyle(PillButtonStyle()).controlSize(.small)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text(tr("Program / project / process")).frame(maxWidth: .infinity, alignment: .leading)
                        Text(tr("Memory footprint")).frame(width: 84, alignment: .trailing)
                        Text(tr("Resident memory")).frame(width: 84, alignment: .trailing)
                        Spacer().frame(width: 190)
                    }.frame(minWidth: 640)
                    Text(tr("Memory footprint") + " · " + tr("Resident memory"))
                }
                .font(Theme.label).foregroundStyle(Theme.textTertiary)
                .padding(.horizontal, 14).padding(.vertical, 8)
                ForEach(list) { p in
                    InspectorDivider(inset: 14)
                    programRow(p, top: top)
                }
                if visible.count > 15 {
                    InspectorDivider(inset: 0)
                    Button(showAll ? tr("Show fewer") : tr("Show all %1$@", String(visible.count))) {
                        withAnimation(Theme.standard.unlessReduced(reduceMotion)) { showAll.toggle() }
                    }
                    .buttonStyle(.plain).font(Theme.secondary.weight(.medium)).foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity).padding(.vertical, 9).contentShape(Rectangle()).hoverHighlight()
                }
            }
            .glass()
            if model.unreadableCount > 0 {
                Text(tr("%1$@ processes have no footprint reading; resident estimates and missing values are marked.", String(model.unreadableCount)))
                    .font(Theme.caption).foregroundStyle(Theme.caution)
            }
            if search.isEmpty { systemProcesses }
        }
    }

    /// Processes of root and other users. The list above cannot hold them, and leaving them out unsaid
    /// makes it look complete.
    @ViewBuilder var systemProcesses: some View {
        if let system = model.systemMemory {
            if !system.available {
                Text(SystemMemory.unavailableText).font(Theme.caption).foregroundStyle(Theme.caution)
            } else if !system.listed.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text(tr("Processes of root and other users (Thermo does not end them)"))
                        .font(Theme.label).foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                    ForEach(Array(system.listed.prefix(6))) { p in
                        InspectorDivider(inset: 14)
                        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name).font(Theme.body).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                Text(verbatim: "PID \(p.pid) · \(p.user)").font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                            }
                            Spacer(minLength: Theme.Space.s)
                            Text(p.sizes).font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                                .multilineTextAlignment(.trailing)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .help(p.executable ?? p.name)
                        .accessibilityElement(children: .combine)
                    }
                }
                .glass()
            }
        }
    }

    /// What the last action did, shown above the list so it is visible from any row.
    @ViewBuilder var actionNotices: some View {
        if let u = pulse.unresponsive {
            HStack(spacing: 10) {
                NoticeBanner(text: SystemPulse.unresponsiveText(u), dismiss: { pulse.dismissUnresponsive() })
                Button(u.appPath != nil ? tr("Force quit…") : tr("Force end…")) { var forced = u; forced.force = true; stopping = forced }
                    .buttonStyle(PillButtonStyle(prominent: true, color: Theme.danger)).controlSize(.small)
            }
        }
        ForEach(pulse.closedAppsToOffer()) { app in
            HStack(spacing: 10) {
                NoticeBanner(text: tr("%1$@ was closed from here. Reopening it brings back its windows the way it does after any launch.", app.name),
                             dismiss: { pulse.dismissClosed(app) })
                Button(tr("Open again")) { pulse.reopen(app) }.buttonStyle(PillButtonStyle()).controlSize(.small)
            }
        }
        if let done = tools.feedback, section != .tools { NoticeBanner(text: done, dismiss: { tools.feedback = nil }) }
        ForEach([pulse.quitProblem, pulse.restartProblem, pulse.actionFeedback].compactMap { $0 }, id: \.self) { t in
            NoticeBanner(text: t)
        }
    }

    func metric(_ memory: Int, _ kind: MachinePulse.MemoryMetric?) -> String {
        if kind == .unavailable || kind == .mixed { return "—" }
        return (kind == .residentEstimate ? "≈ " : "") + MemoryFormat.string(kibibytes: memory)
    }

    func toggleProgram(_ id: String) {
        withAnimation(Theme.standard.unlessReduced(reduceMotion)) {
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        }
    }

    func programRow(_ program: MemoryProgram, top: Double) -> some View {
        let isOpen = expanded.contains(program.id) || program.contexts.contains(where: matchesPID)
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                Button { toggleProgram(program.id) } label: { DisclosureChevron(expanded: isOpen) }
                    .buttonStyle(.plain).accessibilityLabel(tr("Inspect %1$@", program.name))
                if let app = program.contexts.first?.app {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app)).resizable().frame(width: 22, height: 22)
                } else {
                    Image(systemName: "terminal").font(Theme.label).foregroundStyle(Theme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white.opacity(0.07)))
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(program.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                            .help(program.name)
                        Text("×\(program.processCount)").font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                    }
                    Text(programSubtitle(program, open: isOpen))
                        .font(Theme.caption).foregroundStyle(Theme.textTertiary)
                }.frame(idealWidth: 200, maxWidth: .infinity, alignment: .leading)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.07))
                        Capsule().fill(Theme.accent.opacity(0.8)).frame(width: g.size.width * CGFloat(min(1, max(0, Double(sortByResident ? program.residentKB ?? 0 : (program.memoryMetric == .mixed || program.memoryMetric == .unavailable ? 0 : program.memoryKB)) / top))))
                    }
                }.frame(width: 56, height: 4).accessibilityHidden(true)
                Text(metric(program.memoryKB, program.memoryMetric)).foregroundStyle(Theme.textPrimary).frame(width: 84, alignment: .trailing)
                    .contentTransition(.numericText())
                Text(program.residentKB.map { MemoryFormat.string(kibibytes: $0) } ?? "—").foregroundStyle(Theme.textTertiary).frame(width: 84, alignment: .trailing)
                Group {
                    if let target = program.actionTarget { actions(target, emphasizeRestart: false) }
                    else if let all = programStop(program) { endAllButton(all) }
                    else { Color.clear.frame(height: 1) }
                }.frame(width: 190, alignment: .trailing)
            }.frame(minWidth: 640)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Button { if isOpen { expanded.remove(program.id) } else { expanded.insert(program.id) } } label: {
                            Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        }.buttonStyle(.plain).accessibilityLabel(tr("Inspect %1$@", program.name))
                        Text(program.name).font(Theme.rowTitle).lineLimit(1).truncationMode(.middle)
                        Text("×\(program.processCount)").foregroundStyle(Theme.textSecondary).fixedSize()
                        Spacer(minLength: 0)
                        Text(metric(program.memoryKB, program.memoryMetric)).fixedSize()
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(programSubtitle(program, open: isOpen))
                                .lineLimit(1)
                            Text(tr("%1$@: %2$@", tr("Resident memory"), program.residentKB.map { MemoryFormat.string(kibibytes: $0) } ?? "—"))
                        }.font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        Spacer(minLength: 4)
                        if let target = program.actionTarget { actions(target, emphasizeRestart: false) }
                        else if let all = programStop(program) { endAllButton(all) }
                    }
                }
            }.font(Theme.secondary.monospacedDigit())
            .contentShape(Rectangle())
            .onTapGesture { toggleProgram(program.id) }
            .contextMenu { if let target = program.actionTarget { rowMenu(target) } }
            if isOpen {
                VStack(alignment: .leading, spacing: 8) {
                    strandedNotice(program)
                    gapNotice(program)
                    programTrend(program)
                    ForEach(program.contexts) { h in contextRow(h, showActions: program.actionTarget == nil) }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .hoverHighlight()
    }

    @ViewBuilder func programTrend(_ program: MemoryProgram) -> some View {
        let points = MemoryTrends.points(for: program.id, records: model.programReadings)
        if let first = points.first, let last = points.last, points.count >= 2 {
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("Program footprint: %1$@ → %2$@ over %3$@",
                        MemoryFormat.string(kibibytes: first.memoryKB), MemoryFormat.string(kibibytes: last.memoryKB),
                        MemorySuspects.duration(last.sampled.timeIntervalSince(first.sampled))))
                Chart(points) { p in
                    LineMark(x: .value("t", p.sampled), y: .value("GiB", Double(p.memoryKB) / 1_048_576))
                        .foregroundStyle(Theme.accent).interpolationMethod(.monotone)
                }.frame(height: 65).chartXAxis(.hidden)
                    .chartYAxis { AxisMarks { v in
                        AxisGridLine()
                        AxisValueLabel { if let d = v.as(Double.self) { Text(String(format: "%.1f GiB", d)) } }
                    } }
                // With processes left behind the notice above says what the growth is made of.
                if let leak = leakText(program) {
                    Label(leak, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.caution)
                        .fixedSize(horizontal: false, vertical: true)
                } else if stranded(program).count == 0 {
                    Text(tr("Program totals include changing workloads; growth alone does not prove a leak."))
                        .foregroundStyle(Theme.textSecondary)
                }
            }.font(Theme.caption).padding(.leading, 32).padding(.trailing, 16)
        } else {
            Text(tr("Program trend appears after comparable samples are collected."))
                .font(Theme.caption).foregroundStyle(Theme.textSecondary).padding(.leading, 32)
        }
    }

    /// The leak verdict for a program, with what restarting it involves when it is a system service.
    func leakText(_ program: MemoryProgram) -> String? {
        guard let text = model.suspects.first(where: { $0.id == program.id })?.leakText else { return nil }
        let service = program.contexts.allSatisfy { h in !(h.parts ?? []).isEmpty && (h.parts ?? []).allSatisfy { $0.restartableService == true } }
        return service ? MachinePulse.sentences(text, tr("It is a system service: macOS starts it again the next time it is needed.")) : text
    }

    /// Why the two columns are far apart: most of the footprint is compressed or in swap.
    @ViewBuilder func gapNotice(_ program: MemoryProgram) -> some View {
        if let resident = program.residentKB,
           MemoryGap.outOfRAMKB(footprintKB: program.memoryKB, residentKB: resident, metric: program.memoryMetric) != nil {
            Text(MemoryGap.text(footprintKB: program.memoryKB, residentKB: resident,
                                swapUsed: model.breakdown?.swapReadable == false ? nil : model.breakdown?.swapUsed,
                                swapFiles: model.breakdown?.swapFiles))
                .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 32).padding(.trailing, 16)
        }
    }

    /// The restart of one on-demand system service, or nil for every other process.
    func serviceStop(_ h: MachinePulse.Hog, _ p: MachinePulse.Part) -> SystemPulse.ServiceStop? {
        guard p.restartableService == true, p.stop == nil, h.app == nil,
              let identity = h.processIdentities?.first(where: { $0.pid == p.pid }) else { return nil }
        return SystemPulse.ServiceStop(identity: identity, name: h.name, memoryKB: p.memoryMetric == .footprint || p.memoryMetric == nil ? p.memoryKB : 0)
    }

    /// A button of its own only when the service holds enough to matter or looks like it leaks;
    /// smaller ones keep the action in the context menu.
    func showsServiceButton(_ target: SystemPulse.ServiceStop, leaking: Bool) -> Bool {
        leaking || target.memoryKB >= SystemService.buttonFloorKB
    }

    func isLeaking(_ h: MachinePulse.Hog) -> Bool {
        let id = (h.app == nil ? "program:cmd:" : "program:app:") + h.name.lowercased()
        return model.suspects.contains { $0.id == id && $0.leak != nil }
    }

    func serviceButton(_ target: SystemPulse.ServiceStop, leaking: Bool) -> some View {
        let busy = pulse.ending.contains(target.identity.pid)
        return Button(busy ? tr("Restarting…") : tr("Restart")) { restartingService = target }
            .buttonStyle(PillButtonStyle(prominent: leaking, color: Theme.caution)).controlSize(.small).disabled(busy)
            .help(tr("Restart to give its memory back; macOS starts it again on demand."))
            .accessibilityLabel(tr("Restart %1$@ (PID %2$@)?", target.name, String(target.identity.pid)))
    }

    func contextChevron(_ h: MachinePulse.Hog, open: Bool) -> some View {
        Button { if open { expandedContexts.remove(h.id) } else { expandedContexts.insert(h.id) } } label: {
            DisclosureChevron(expanded: open).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(tr("Inspect %1$@", h.project ?? h.app ?? tr("Unknown project")))
        .accessibilityValue(open ? tr("Expanded") : tr("Collapsed"))
    }

    func contextRow(_ h: MachinePulse.Hog, showActions: Bool) -> some View {
        let isOpen = expandedContexts.contains(h.id) || matchesPID(h) || Self.reviewOpensProcesses
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                contextChevron(h, open: isOpen)
                VStack(alignment: .leading, spacing: 2) {
                    Text(h.project ?? h.app ?? tr("Unknown project")).lineLimit(1).truncationMode(.middle).help(h.project ?? h.app ?? "")
                    Text(detail(h)).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                // A long detail line wraps instead of pushing the whole row into the narrow layout.
                }.frame(idealWidth: 220, maxWidth: .infinity, alignment: .leading)
                Text(metric(h.memoryKB, h.memoryMetric)).frame(width: 84, alignment: .trailing)
                Text(h.residentKB.map { MemoryFormat.string(kibibytes: $0) } ?? "—").foregroundStyle(Theme.textSecondary).frame(width: 84, alignment: .trailing)
                Group { if showActions { actions(h, emphasizeRestart: false) } else { Color.clear.frame(height: 1) } }
                    .frame(width: 190, alignment: .trailing)
            }
                .frame(minWidth: 600)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        contextChevron(h, open: isOpen)
                        Text(h.project ?? h.app ?? tr("Unknown project")).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text(metric(h.memoryKB, h.memoryMetric)).fixedSize()
                    }
                    Text(detail(h)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    HStack {
                        Text(tr("Resident memory") + ": " + (h.residentKB.map { MemoryFormat.string(kibibytes: $0) } ?? "—"))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer(minLength: 4)
                        if showActions { actions(h, emphasizeRestart: false) }
                    }
                }
            }
            if isOpen, let parts = h.parts {
                ForEach(parts, id: \.pid) { p in partRow(h, p) }
            }
        }.font(Theme.caption.monospacedDigit()).padding(.leading, 20)
        .contextMenu { if showActions { rowMenu(h) } }
    }

    /// One process. It carries its own End, so a single process can go without its whole row.
    func partRow(_ h: MachinePulse.Hog, _ p: MachinePulse.Part) -> some View {
        let target = singleStop(h, p)
        // A row that is this one process already carries the End; here it stays in the context menu.
        let button = h.pids.count > 1 ? target : nil
        let service = serviceStop(h, p)
        let serviceShown = h.pids.count > 1 ? service.flatMap { showsServiceButton($0, leaking: isLeaking(h)) ? $0 : nil } : nil
        // Verbatim: a PID is an identifier, not a quantity, so no thousands separator.
        let title = [p.starterExited == true ? tr("starter has exited") : MachinePulse.roleName(p.role), "PID \(p.pid)", p.uptime.map { tr("running for %1$@", MemorySuspects.duration($0)) }]
            .compactMap { $0 }.joined(separator: " · ")
        let footprint = metric(p.memoryKB, p.memoryMetric)
        let resident = p.residentKB.map { MemoryFormat.string(kibibytes: $0) } ?? "—"
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                Text(verbatim: title).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Text(footprint).frame(width: 84, alignment: .trailing)
                Text(resident).frame(width: 84, alignment: .trailing)
                Group {
                    if let button { endButton(button) }
                    else if let serviceShown { serviceButton(serviceShown, leaking: isLeaking(h)) }
                    else { Color.clear.frame(height: 1) }
                }
                    .frame(width: 190, alignment: .trailing)
            }.frame(minWidth: 600)
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                    Text("\(tr("Memory footprint")): \(footprint) · \(tr("Resident memory")): \(resident)")
                }
                Spacer(minLength: 4)
                if let button { endButton(button) }
                else if let serviceShown { serviceButton(serviceShown, leaking: isLeaking(h)) }
            }
        }
        .foregroundStyle(Theme.textSecondary).padding(.leading, 32)
        .contentShape(Rectangle())
        .contextMenu {
            if let target {
                Button(tr("End…")) { stopping = target }
                Button(tr("Force end…")) { var forced = target; forced.force = true; stopping = forced }
            } else if let forced = singleStop(h, p, force: true) {
                Button(tr("Force quit…")) { stopping = forced }
            } else if let service {
                Button(tr("Restart service…")) { restartingService = service }
            }
            Button(tr("Copy PID")) { copy(String(p.pid)) }
        }
    }

    func endAllButton(_ all: SystemPulse.ProgramStop) -> some View {
        let busy = pulse.endingPrograms.contains(all.id)
        return Button(busy ? tr("Stopping…") : tr("End all")) { stoppingProgram = all }
            .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(busy)
            .help(tr("End all %1$@ %2$@ processes?", String(all.identities.count), all.name))
            .accessibilityLabel(tr("End all %1$@ %2$@ processes?", String(all.identities.count), all.name))
    }

    /// The program-wide End for a command-line program spread over several project rows. It is the
    /// sum of rows that each offer End themselves, with the identities each row was read with;
    /// a row that is protected or an agent session is counted as left alone, never added.
    func programStop(_ program: MemoryProgram) -> SystemPulse.ProgramStop? {
        guard program.contexts.count > 1 else { return nil }
        let endable = program.contexts.filter { h in
            h.app == nil && h.quittable && (h.processIdentities?.count ?? 0) == h.pids.count && !h.pids.isEmpty
        }
        guard !endable.isEmpty else { return nil }
        return SystemPulse.ProgramStop(id: program.id, name: program.name,
                                       rows: endable.map { .init(project: $0.project, identities: $0.processIdentities ?? []) },
                                       leftAlone: program.processCount - endable.reduce(0) { $0 + $1.pids.count },
                                       memoryKB: endable.reduce(0) { $0 + $1.memoryKB })
    }

    func stranded(_ program: MemoryProgram) -> (count: Int, memoryKB: Int, stop: SystemPulse.ProgramStop?) {
        guard let stop = SystemPulse.ProgramStop.starterExited(in: program) else { return (0, 0, nil) }
        return (stop.identities.count, stop.memoryKB, stop)
    }

    /// Says what the left-behind processes are and offers to end only those. It states what was read;
    /// a server started on purpose to keep running looks the same, so it never calls them safe to end.
    @ViewBuilder func strandedNotice(_ program: MemoryProgram) -> some View {
        let left = stranded(program)
        if let stop = left.stop {
            let busy = pulse.endingPrograms.contains(stop.id)
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.caution)
                VStack(alignment: .leading, spacing: 3) {
                    Text(left.count == program.processCount
                         ? tr("All %1$@ processes were started by a program that has since exited. Nothing is managing them, and they hold %2$@.",
                              String(left.count), MemoryFormat.string(kibibytes: left.memoryKB))
                         : tr("%1$@ of %2$@ processes were started by a program that has since exited. Nothing is managing them, and they hold %3$@.",
                              String(left.count), String(program.processCount), MemoryFormat.string(kibibytes: left.memoryKB)))
                        .foregroundStyle(Theme.textPrimary)
                    Text(MachinePulse.sentences(MachinePulse.toolNote(program.name) ?? "",
                                                tr("Leftovers of a finished test run or build look like this and can be ended. A server you started to keep running in the background looks the same: check the folders below first.")))
                        .foregroundStyle(Theme.textSecondary)
                }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                Button(busy ? tr("Stopping…") : tr("End these %1$@…", String(left.count))) { stoppingProgram = stop }
                    .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(busy)
            }
            .font(Theme.caption).padding(10).padding(.leading, 0)
            .background(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous).fill(Theme.caution.opacity(0.08)))
            .padding(.leading, 32).padding(.trailing, 16)
        }
    }

    func endButton(_ target: SystemPulse.SingleStop) -> some View {
        let busy = pulse.ending.contains(target.identity.pid)
        return Button(busy ? tr("Stopping…") : tr("End")) { stopping = target }
            .buttonStyle(PillButtonStyle()).controlSize(.small).disabled(busy)
            .accessibilityLabel(tr("End %1$@ (PID %2$@)?", target.name, String(target.identity.pid)))
    }

    /// The hand-picked action for one process, or nil when it has none: system processes and
    /// Thermo are never stopped, and an app's own process leaves through Quit unless forced.
    func singleStop(_ h: MachinePulse.Hog, _ p: MachinePulse.Part, force: Bool = false) -> SystemPulse.SingleStop? {
        guard let kind = p.stop, let identity = h.processIdentities?.first(where: { $0.pid == p.pid }) else { return nil }
        // Only the checked application identity says which process is the app itself; a role of
        // "main" is also what every helper without a Chromium type reports.
        if h.app != nil && h.applicationIdentity == nil { return nil }
        let appMain = h.app != nil && h.applicationIdentity?.pid == p.pid
        if appMain && !force { return nil }
        let name: String
        if h.app != nil { name = appMain ? h.name : "\(h.name) · \(MachinePulse.roleName(p.role))" }
        else { name = h.name }
        // The folder goes beside the command, not into the name: a long path pushed the PID out of the title.
        return SystemPulse.SingleStop(identity: identity, name: name, folder: h.app == nil ? h.project : nil, application: h.app != nil,
                                      appPath: appMain ? h.app : nil,
                                      agentSession: kind == .agentSession, force: force, memoryKB: p.memoryKB)
    }

    func stopSummary(_ s: SystemPulse.SingleStop) -> String {
        if s.agentSession {
            return MachinePulse.sentences(
                s.force ? tr("This AI agent process is stopped at once (SIGKILL), without a chance to finish what it is writing.")
                        : tr("This ends one AI agent process. Every task it is running stops, and commands it started may stop with it."),
                tr("Saved conversations stay on the disk; reopen one from the agent's session list (Claude Code: run claude --resume in the same folder)."))
        }
        if s.force {
            return s.application ? tr("It is stopped at once (SIGKILL), the same as Force Quit. Unsaved work in it is lost.")
                                 : tr("The process is stopped at once (SIGKILL); it cannot save anything first.")
        }
        return s.application ? tr("This one helper process of the app is asked to stop (SIGTERM). The page, extension or task it runs closes or reloads; the app stays open.")
                             : tr("The process is asked to stop (SIGTERM). If it is still running after 5 seconds, Thermo offers to force it. Unsaved work in it may be lost.")
    }

    /// `--inspect-processes` (offscreen review only): project rows start open, down to their processes.
    static let reviewOpensProcesses = CommandLine.arguments.contains("--main") && CommandLine.arguments.contains("--inspect-processes")

    /// Search that is all digits is a PID search: rows holding a match open by themselves.
    func matchesPID(_ h: MachinePulse.Hog) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2, query.allSatisfy(\.isNumber) else { return false }
        return h.pids.contains { String($0).contains(query) }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @ViewBuilder func rowMenu(_ h: MachinePulse.Hog) -> some View {
        if h.quittable { Button(h.app != nil ? tr("Quit %1$@…", h.name) : tr("End %1$@…", h.name)) { confirming = h } }
        if h.app != nil, let pid = h.applicationIdentity?.pid, let main = h.parts?.first(where: { $0.pid == pid }),
           let forced = singleStop(h, main, force: true) {
            Button(tr("Force quit…")) { stopping = forced }
        }
        if let processes = h.parts, processes.count == 1, let service = serviceStop(h, processes[0]) {
            Button(tr("Restart service…")) { restartingService = service }
        }
        Button(h.pids.count == 1 ? tr("Copy PID") : tr("Copy PIDs")) { copy(h.pids.map { String($0) }.joined(separator: " ")) }
    }

    func openProcesses(of h: MachinePulse.Hog) {
        withAnimation(Theme.standard.unlessReduced(reduceMotion)) {
            expanded.insert((h.app == nil ? "program:cmd:" : "program:app:") + h.name.lowercased())
            expandedContexts.insert(h.id)
        }
    }

    /// "Expand for processes" only while there is something to expand to.
    func programSubtitle(_ program: MemoryProgram, open: Bool) -> String {
        let app = program.contexts.first?.app != nil
        let left = stranded(program).count
        if !open, left > 0 { return tr("%1$@ left running after their starter exited · expand for details", String(left)) }
        if !app, program.projects.isEmpty { return open ? tr("Command-line program") : tr("Command-line program · expand for processes") }
        if open { return app ? tr("Application") : trCount(program.projects.count, "%1$@ project", "%1$@ projects") }
        return app ? tr("App · expand for processes") : trCount(program.projects.count, "%1$@ project · expand for processes", "%1$@ projects · expand for processes")
    }

    func detail(_ h: MachinePulse.Hog) -> String {
        var parts = [tr("%1$@ processes", String(h.pids.count))]
        if let o = h.owner { parts.append(tr("started by %1$@", o)) }
        if let up = h.uptime { parts.append(tr("oldest process: %1$@", MemorySuspects.duration(up))) }
        let left = (h.parts ?? []).filter { $0.starterExited == true }.count
        if left > 0 { parts.append(left == h.pids.count ? tr("starter has exited") : tr("%1$@ whose starter has exited", String(left))) }
        if !h.quittable {
            let processes = h.parts ?? []
            let choosable = processes.filter { singleStop(h, $0) != nil }.count
            if processes.contains(where: { $0.stop == .agentSession }) {
                parts.append(processes.count == 1 ? tr("AI agent session") : tr("AI agent sessions"))
            } else if choosable > 0 {
                parts.append(tr("some of its processes are protected"))
            } else if !processes.isEmpty, processes.allSatisfy({ $0.restartableService == true }) {
                parts.append(tr("system service, macOS restarts it on demand"))
            } else {
                parts.append(tr("system process, cannot be ended"))
            }
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder func actions(_ h: MachinePulse.Hog, emphasizeRestart: Bool) -> some View {
        HStack(spacing: 6) {
            if ChromeInspector.isBrowser(h.name) {
                Button(tr("Pages")) {
                    navigation.showBrowser(h)
                }
                .buttonStyle(PillButtonStyle()).controlSize(.small).help(tr("Which of its pages use the memory"))
            }
            if h.quittable && h.app != nil {
                Button(pulse.restarting == h.name ? tr("Restarting…") : tr("Restart")) { restartTarget = h }
                    .buttonStyle(PillButtonStyle(prominent: emphasizeRestart, color: Theme.caution)).controlSize(.small)
                    .disabled(pulse.restarting != nil || pulse.quitting.contains(h.id))
            }
            if h.app == nil, let processes = h.parts, processes.count == 1, let service = serviceStop(h, processes[0]) {
                if showsServiceButton(service, leaking: isLeaking(h)) { serviceButton(service, leaking: isLeaking(h)) }
            } else if h.app == nil, let processes = h.parts, processes.count == 1, let only = singleStop(h, processes[0]) {
                // A row that is one process: its End is the row's End, with the offer to force it.
                endButton(only)
            } else if h.quittable {
                Button(pulse.quitting.contains(h.id) ? tr("Stopping…") : h.app != nil ? tr("Quit") : tr("End")) { confirming = h }
                    .buttonStyle(PillButtonStyle()).controlSize(.small)
                    .disabled(pulse.quitting.contains(h.id) || pulse.restarting == h.name)
            } else if h.parts?.contains(where: { singleStop(h, $0) != nil }) == true {
                Button(tr("Choose a process")) { openProcesses(of: h) }
                    .buttonStyle(PillButtonStyle()).controlSize(.small)
                    .help(tr("Its processes are ended one at a time."))
            }
        }
    }

    // MARK: Swap

    func swapExplanation(_ b: MemoryBreakdown) -> String {
        [tr("When programs need more memory than the Mac has, macOS first compresses memory that is not being used, then writes some of it to swap files on the disk. Reading it back from the disk is far slower than memory, which is when the Mac feels slow."),
         tr("Swap files stay until memory frees up and macOS removes them by itself; there is nothing to delete by hand. Restarting the program that holds the memory, or the Mac, gives it back."),
         tr("Swap needs free disk space. With less than about 5 GB free, macOS cannot grow it and asks you to force quit apps."),
         tr("Since startup %1$@ was written to swap and %2$@ read back.",
            MemoryFormat.string(bytes: b.swapOuts * UInt64(vm_kernel_page_size)), MemoryFormat.string(bytes: b.swapIns * UInt64(vm_kernel_page_size)))]
            .joined(separator: "\n\n")
    }
}
