import ThermoUI
import Charts
import AgentCore
import AppKit
import CleanKit
import SwiftUI
import ThermoL10n
import ModuleKit

/// The unchecked boundary owns a serial queue; the mutable sampler never leaves it.
private final class ComputeWorker: @unchecked Sendable {
    private let queue: DispatchQueue
    private let sampler = ComputeSampler()
    private let includeGPU: Bool
    private let readSample: (@Sendable (ScanCancellation) -> ComputeActivity)?
    init(includeGPU: Bool, readSample: (@Sendable (ScanCancellation) -> ComputeActivity)?, queue: DispatchQueue?) {
        self.includeGPU = includeGPU
        self.readSample = readSample
        self.queue = queue ?? DispatchQueue(label: "dev.thermo.compute", qos: .userInitiated)
    }
    func sample(reset: Bool, cancellation: ScanCancellation,
                receive: @escaping @Sendable (ComputeActivity?) -> Void) {
        queue.async {
            guard !cancellation.isCancelled else { receive(nil); return }
            if reset { self.sampler.reset() }
            let previousCancellation = ScanCancellation.current
            ScanCancellation.current = cancellation
            defer { ScanCancellation.current = previousCancellation }
            let reading = self.readSample?(cancellation) ?? self.sampler.sample(includeGPU: self.includeGPU, cancelled: { cancellation.isCancelled })
            receive(cancellation.isCancelled ? nil : reading)
        }
    }
}

@MainActor
final class ComputeModel: ObservableObject {
    struct Point: Identifiable {
        let id = UUID()
        let time: Date
        let cpu: Double?
        let devices: [GPUDeviceActivity]
        var leaders: [Leader] = []
        struct Leader {
            let name: String
            let share: Double
        }
    }
    @Published private(set) var current: ComputeActivity?
    @Published private(set) var history: [Point] = []
    private let worker: ComputeWorker
    private let refreshInterval: TimeInterval
    private let samplingAllowed: @MainActor () -> Bool
    private var timer: Timer?
    private var sampling = false
    private var generation = UUID()
    private var cancellation: ScanCancellation?
    private var resetNextReading = true
    private var visibility = SamplingLeases()
    init(includeGPU: Bool = true, readSample: (@Sendable (ScanCancellation) -> ComputeActivity)? = nil,
         samplingQueue: DispatchQueue? = nil, refreshInterval: TimeInterval = 2, samplingAllowed: @escaping @MainActor () -> Bool = { true }) {
        precondition(refreshInterval.isFinite && refreshInterval > 0)
        self.refreshInterval = refreshInterval
        self.samplingAllowed = samplingAllowed
        worker = ComputeWorker(includeGPU: includeGPU, readSample: readSample, queue: samplingQueue)
    }
    var samplingActive: Bool { timer != nil }
    var sampleInFlight: Bool { sampling }
    func setVisible(_ active: Bool, owner: UUID) {
        visibility.set(owner, active: active)
        reconcileVisibility()
    }
    func reconcileVisibility() {
        if visibility.active && samplingAllowed() { start() } else { stop() }
    }
    func releaseReadingsIfIdle() {
        guard timer == nil else { return }
        if current != nil { current = nil }
        if !history.isEmpty { history = [] }
    }
    func start() {
        guard samplingAllowed(), timer == nil else { return }
        generation = UUID()
        // A covered window only pauses the page: keep what was drawn. The sampler starts from a new
        // baseline, so nothing is averaged over the pause.
        current = nil
        let now = Date()
        history.removeAll { now.timeIntervalSince($0.time) > 1800 }
        resetNextReading = true
        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        sample()
    }
    func stop() {
        timer?.invalidate(); timer = nil; generation = UUID(); cancellation?.cancel()
    }
    private func sample() {
        guard timer != nil, !sampling else { return }
        sampling = true
        let token = generation, cancellation = ScanCancellation()
        self.cancellation = cancellation
        let reset = resetNextReading
        resetNextReading = false
        worker.sample(reset: reset, cancellation: cancellation) { reading in
            DispatchQueue.main.async {
                self.sampling = false
                self.cancellation = nil
                guard self.generation == token, !cancellation.isCancelled, let reading else {
                    // A reopened page waits for physical completion, then refreshes immediately.
                    if self.timer != nil { self.sample() }
                    return
                }
                self.current = reading
                guard self.generation == token, self.timer != nil else { return }
                var point = Point(time: reading.sampled, cpu: reading.cpu, devices: reading.devices)
                if reading.cpu != nil, reading.devices.isEmpty {
                    let cores = Double(max(1, reading.cores))
                    point.leaders = Array(reading.programs.compactMap { program -> Point.Leader? in
                        guard let cpu = program.cpu, cpu > 0 else { return nil }
                        return Point.Leader(name: program.name, share: cpu / cores)
                    }.sorted { $0.share > $1.share }.prefix(3))
                }
                self.history.append(point)
                self.history.removeAll { reading.sampled.timeIntervalSince($0.time) > (reading.devices.isEmpty ? 1800 : 900) }
            }
        }
    }
}

struct ComputePage: View {
    let gpu: Bool
    @ObservedObject private var model: ComputeModel
    private let available: @MainActor () -> Bool
    init(gpu: Bool, model: ComputeModel, available: @escaping @MainActor () -> Bool) {
        self.gpu = gpu; self.available = available
        _model = ObservedObject(wrappedValue: model)
    }
    @State private var minutes = 5
    @State private var baseline: ComputeActivity?
    @State private var inspecting: ComputeModel.Point?
    @AppStorage("computePage.perCore") private var perCore = false
    @State private var search = ""
    @State private var expanded = Set<String>()
    @State private var showAll = false
    @AppStorage("computePage.sort") private var sort = ComputeSort.usage
    @State private var hovered: String?
    @State private var allProcesses = Set<String>()
    @State private var stopping: ComputeStopTarget?
    @State private var stopProblem: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var title: String { gpu ? tr("GPU usage") : tr("CPU usage") }
    func value(_ p: ComputeProgram) -> Double? { gpu ? p.observedGPU : p.cpu }
    var programs: [ComputeProgram] {
        (model.current?.programs ?? []).filter { p in
            (search.isEmpty || (p.name + " " + p.contexts.joined(separator: " ") + " " + p.processes.map { String($0.pid) + " " + $0.name }.joined(separator: " ")).localizedCaseInsensitiveContains(search))
        }.sorted { a, b in
            switch sort {
            case .name:
                let order = a.name.localizedStandardCompare(b.name)
                return order == .orderedSame ? a.id < b.id : order == .orderedAscending
            case .power where !gpu && a.watts != b.watts:
                return (a.watts ?? -1) > (b.watts ?? -1)
            case .processes where a.processes.count != b.processes.count:
                return a.processes.count > b.processes.count
            default:
                let x = value(a) ?? -1, y = value(b) ?? -1
                return x == y ? a.id < b.id : x > y
            }
        }
    }
    /// Intel Macs do not measure it, so the column is left out there.
    var showsPower: Bool { !gpu && (model.current?.programs.contains { $0.watts != nil } ?? false) }
    /// Below a twentieth of a watt nothing is worth a figure.
    static func power(_ watts: Double?) -> String { watts.flatMap { $0 >= 0.05 ? String(format: "%.1f W", $0) : nil } ?? "" }
    func percent(_ value: Double?) -> String { value.map { String(format: "%.1f%%", $0) } ?? "—" }
    var accent: Color { gpu ? Color(red: 0.70, green: 0.52, blue: 1.0) : Theme.accent }

    var body: some View {
        WindowPage(title: title, subtitle: tr("Live readings every 2 seconds while this page is open.")) {
            if gpu, let current = model.current, current.devices.isEmpty {
                NoticeBanner(text: tr("This GPU driver does not expose utilization counters."))
            }
            if gpu { hero } else {
                cpuReview
                CoreSpeedSection()
                LoadReplay()
            }
            programsSection
        }
        .sheet(item: $stopping) { target in
            ConfirmSheet(title: target.title, summary: target.summary, destructive: target.app == nil,
                         heading: tr("What will run"), lines: target.lines,
                         footnote: tr("Thermo never stops system processes, AI agent sessions or itself."),
                         confirmTitle: target.app != nil ? tr("Quit") : tr("End"),
                         confirm: { stopping = nil; stop(target) }, cancel: { stopping = nil })
        }
        .samplingWhileVisible { owner, active in model.setVisible(active, owner: owner) }
        .onDisappear { DispatchQueue.main.async { model.releaseReadingsIfIdle() } }
    }

    var visibleHistory: [ComputeModel.Point] {
        guard !gpu, let end = model.history.last?.time else { return model.history }
        return model.history.filter { end.timeIntervalSince($0.time) <= Double(minutes * 60) }
    }

    func processPercent(_ cpu: Double?) -> String {
        let divisor = gpu || perCore ? 1.0 : Double(max(1, model.current?.cores ?? 1))
        return percent(cpu.map { $0 / divisor })
    }

    @ViewBuilder var cpuReview: some View {
        if let reading = model.current, let busy = reading.cpu {
            let window = visibleHistory
            let now = CPUReview(reading, history: model.history, shown: window)
            ResourceReview("cpu", tone: now.color, title: now.title, detail: now.explanation,
                           metrics: [.init(tr("Whole Mac"), percent(busy)), .init(tr("Idle"), percent(100 - busy)),
                                     .init(tr("Busy cores"), now.coreCount)],
                           sampled: reading.sampled, mark: baseline?.sampled,
                           previous: baseline.map { [percent($0.cpu), percent($0.cpu.map { 100 - $0 }),
                                                     CPUReview($0, history: []).coreCount] } ?? []) {
                baseline = baseline == nil ? reading : nil
            }
            InspectorPanel {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(tr("CPU since opening")).font(Theme.rowTitle)
                        Spacer()
                        ThermoTabs(selection: $minutes, options: [1, 5, 30].map { ($0, tr("%1$@ min", String($0))) },
                                   size: .small, label: tr("Time range"))
                            .onChange(of: minutes) { _ in inspecting = nil }
                    }
                    chart.chartOverlay { proxy in
                        GeometryReader { geo in
                            let rect = geo[proxy.plotAreaFrame]
                            Rectangle().fill(.clear).contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                    guard let t: Date = proxy.value(atX: value.location.x - rect.minX) else { return }
                                    inspecting = window.min { abs($0.time.timeIntervalSince(t)) < abs($1.time.timeIntervalSince(t)) }
                                })
                        }
                    }
                    if let point = inspecting ?? window.last {
                        HStack(spacing: 8) {
                            Text(point.time, style: .time).monospacedDigit()
                            Text(percent(point.cpu)).foregroundStyle(Theme.accent)
                            if inspecting != nil {
                                Button(tr("Back to live")) { inspecting = nil }.buttonStyle(PillButtonStyle()).controlSize(.small)
                            } else {
                                Button(tr("View peak")) { inspecting = window.max { ($0.cpu ?? -1) < ($1.cpu ?? -1) } }
                                    .buttonStyle(PillButtonStyle()).controlSize(.small)
                            }
                            Spacer()
                            Text(tr("Mean %1$@", percent(now.mean)))
                        }.font(Theme.secondary).foregroundStyle(Theme.textSecondary)
                        if !point.leaders.isEmpty {
                            Text(point.leaders.map { $0.name + "  " + percent($0.share) }.joined(separator: "     ·     "))
                                .font(Theme.secondary.monospacedDigit()).foregroundStyle(Theme.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }.padding(16)
            }
        } else { SkeletonList(rows: 3) }
    }

    // MARK: Hero

    /// The gauge (one per GPU) with what it measures, and the curve since the page opened.
    var hero: some View {
        InspectorPanel {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: Theme.Space.l) {
                    deviceReadout.frame(width: 260, alignment: .leading)
                    Divider()
                    historyPlot.frame(minWidth: 250)
                }
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    deviceReadout
                    Divider()
                    historyPlot
                }
            }
            .padding(Theme.Space.l)
        }
    }

    private var deviceReadout: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            if gpu {
                ForEach(model.current?.devices ?? []) { device in
                    gauge(device.name, value: device.percent, detail: tr("Whole-device utilization"))
                }
                if model.current?.devices.isEmpty ?? true { gauge(tr("GPU usage"), value: nil, detail: nil) }
            } else {
                gauge(tr("Whole-machine CPU"), value: model.current?.cpu,
                      detail: tr("%1$@ logical cores · 100%% means the whole machine is busy", String(model.current?.cores ?? ProcessInfo.processInfo.activeProcessorCount)))
            }
        }
    }

    private var historyPlot: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text(tr("Usage since opening this page (up to 15 minutes)")).font(Theme.label).foregroundStyle(Theme.textSecondary)
            if model.history.count > 1 { chart } else {
                Label(tr("Waiting for two samples…"), systemImage: "clock").font(Theme.secondary).foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func gauge(_ name: String, value: Double?, detail: String?) -> some View {
        HStack(spacing: Theme.Space.l) {
            RingGauge(value: value.map { $0 / 100 }, text: percent(value), caption: gpu ? "GPU" : "CPU", size: 104)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary)
                if let detail {
                    Text(detail).font(Theme.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// The whole CPU or one GPU, cut where the page was paused or a reading is missing.
    struct UsageLine: Identifiable {
        let id: UInt64
        let name: String
        let samples: [HistoryChartSample]
    }

    static func usageLines(_ points: [ComputeModel.Point], gpu: Bool) -> [UsageLine] {
        func samples(_ value: (ComputeModel.Point) -> Double?) -> [HistoryChartSample] {
            HistoryChartSample.samples(points, time: \.time, maximumInterval: CPUReview.maximumInterval, value: value)
        }
        guard gpu else { return [UsageLine(id: 0, name: "CPU", samples: samples { $0.cpu })] }
        return (points.last?.devices ?? []).enumerated().map { index, device in
            UsageLine(id: device.id, name: device.name + " · GPU " + String(index + 1),
                      samples: samples { point in point.devices.first { $0.id == device.id }?.percent })
        }
    }

    @ChartContentBuilder
    private func usageMarks(_ sample: HistoryChartSample, line: UsageLine, single: Bool) -> some ChartContent {
        let x = PlottableValue.value("Time", sample.time)
        let y = PlottableValue.value("Usage", sample.value)
        let series = PlottableValue.value("Segment", "\(line.id)-\(sample.segment)")
        if single {
            // One CPU and one GPU draw the same way, so the two pages read alike.
            if sample.isolated {
                PointMark(x: x, y: y).symbolSize(22).foregroundStyle(accent)
            } else {
                AreaMark(x: x, y: y, series: series)
                    .foregroundStyle(LinearGradient(colors: [accent.opacity(0.30), accent.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    .interpolationMethod(.monotone)
                LineMark(x: x, y: y, series: series).foregroundStyle(accent).interpolationMethod(.monotone)
            }
        } else if sample.isolated {
            PointMark(x: x, y: y).symbolSize(22).foregroundStyle(by: .value("Device", line.name))
        } else {
            LineMark(x: x, y: y, series: series).foregroundStyle(by: .value("Device", line.name)).interpolationMethod(.monotone)
        }
    }

    var chart: some View {
        let points = visibleHistory
        let lines = Self.usageLines(points, gpu: gpu)
        return Chart {
            ForEach(lines) { line in
                ForEach(line.samples) { sample in usageMarks(sample, line: line, single: lines.count == 1) }
            }
            if !gpu, let inspecting, let v = inspecting.cpu, points.contains(where: { $0.id == inspecting.id }) {
                RuleMark(x: .value("Time", inspecting.time)).foregroundStyle(Theme.textSecondary)
                PointMark(x: .value("Time", inspecting.time), y: .value("Usage", v)).foregroundStyle(Theme.accent)
            }
        }
        .chartYScale(domain: 0...100)
        // The first minute keeps a one-minute axis, so a freshly opened page has no per-second
        // ticks and the newest label is not clipped at the right edge.
        .chartXScale(domain: chartDomain)
        // One GPU needs no legend; the name is already beside the gauge.
        .chartLegend((model.current?.devices.count ?? 0) > 1 ? .visible : .hidden)
        .chartYAxis { AxisMarks(values: [0, 50, 100]) { v in
            AxisGridLine().foregroundStyle(Theme.hairline)
            AxisValueLabel { if let d = v.as(Double.self) { Text("\(Int(d))%").font(Theme.caption).foregroundStyle(Theme.textTertiary) } }
        } }
        // Three marks inside the span, never at its end, so the newest label is not clipped by the frame.
        .chartXAxis { AxisMarks(values: chartAxisDates) { _ in
            AxisValueLabel(format: .dateTime.hour().minute().second()).font(Theme.caption).foregroundStyle(Theme.textTertiary)
        } }
        .frame(height: 120)
    }

    var chartAxisDates: [Date] {
        let domain = chartDomain
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        return [0.75, 0.5, 0.25].map { domain.upperBound.addingTimeInterval(-span * $0) }
    }

    var chartDomain: ClosedRange<Date> {
        let last = model.history.last?.time ?? Date()
        let first = visibleHistory.first?.time ?? last
        return min(first, last.addingTimeInterval(-60))...last
    }

    // MARK: Programs

    var programsSection: some View {
        let programs = self.programs
        let previewIDs = snapshotOpen(in: programs)
        let list = showAll || !search.isEmpty ? programs : Array(programs.prefix(30))
        let top = max(100, programs.compactMap(value).max() ?? 100)
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            SectionHeader(title: tr("Usage by program")) {
                HStack(spacing: Theme.Space.s) {
                    // Both pages share the choice, but only the CPU page can sort by power.
                    Picker(tr("Sort"), selection: Binding(get: { sort == .power && !showsPower ? .usage : sort }, set: { sort = $0 })) {
                        ForEach(ComputeSort.allCases.filter { $0 != .power || showsPower }) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                    .help(tr("Sort programs"))
                    if let date = model.current?.sampled {
                        Text(date, style: .time).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                    }
                    InfoButton(text: gpu ? tr("GPU time rate covers reporting clients only. Parallel GPU work can exceed 100%; it is not a share of the device gauge. Missing counters show —.")
                               : !perCore ? tr("Program shares use the entire Mac as 100%. Missing samples show —.") : tr("Program CPU: 100% equals one logical core, so multi-core programs can exceed 100%. Protected or unreadable processes show —."))
                }
            }
            HStack {
                SearchField(text: $search, prompt: tr("Search program, project or PID"))
                if !gpu {
                    ThermoTabs(selection: $perCore, options: [(false, tr("Whole Mac")), (true, tr("Per core"))],
                               size: .small, label: tr("CPU scale"))
                }
            }
            if let stopProblem { NoticeBanner(text: stopProblem, dismiss: { self.stopProblem = nil }) }
            if gpu, !programs.isEmpty, programs.allSatisfy({ $0.observedGPU == nil }) {
                NoticeBanner(text: tr("No program GPU rates available yet. New clients need two samples; this driver may not expose program counters."))
            }
            if model.current == nil {
                SkeletonList(rows: 6)
            } else if list.isEmpty {
                InspectorPanel { EmptyState(symbol: "magnifyingglass", title: tr("No matching items")) }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, program in
                        if i > 0 { InspectorDivider(inset: Theme.Space.l) }
                        programRow(program, top: top, previewOpen: previewIDs.contains(program.id), previewHovered: previewIDs.first == program.id)
                    }
                    if !showAll && search.isEmpty && programs.count > 30 {
                        InspectorDivider(inset: 0)
                        Button(tr("Show all programs")) {
                            withAnimation(Theme.standard.unlessReduced(reduceMotion)) { showAll = true }
                        }
                        .buttonStyle(.plain).font(Theme.secondary.weight(.medium)).foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity).padding(.vertical, Theme.Space.s).contentShape(Rectangle()).hoverHighlight()
                    }
                }
                .glass()
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            }
        }
    }

    func toggle(_ id: String) {
        withAnimation(Theme.standard.unlessReduced(reduceMotion)) {
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        }
    }

    func programRow(_ program: ComputeProgram, top: Double, previewOpen: Bool, previewHovered: Bool) -> some View {
        let open = expanded.contains(program.id) || previewOpen
        let v = value(program)
        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.m) {
                DisclosureChevron(expanded: open)
                // The same icon the Memory page shows, so one program looks the same on both pages.
                if let app = program.app {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app)).resizable().frame(width: 20, height: 20).accessibilityHidden(true)
                } else {
                    Image(systemName: "terminal").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textSecondary)
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white.opacity(0.07)))
                        .accessibilityHidden(true)
                }
                HStack(spacing: Theme.Space.xs) {
                    Text(program.name).font(Theme.rowTitle).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    Text("×\(program.processes.count)").font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.surfaceRaised)
                        Capsule().fill(accent.opacity(0.85)).frame(width: g.size.width * CGFloat(min(1, max(0, (v ?? 0) / top))))
                    }
                }
                .frame(width: 64, height: 4).accessibilityHidden(true)
                if showsPower {
                    Text(Self.power(program.watts)).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                        .help(tr("Power this program's CPU work draws, as macOS measures it. The GPU, display and radios are not included."))
                        .frame(width: 52, alignment: .trailing)
                }
                // Idle programs (0.0%) step back, so the ones doing work stand out in a long list.
                Text(processPercent(v)).font(Theme.figure(.row)).foregroundStyle(v == nil || v == 0 ? Theme.textTertiary : Theme.textPrimary)
                    // Which processes the figure covers is a detail; on every row it was noise.
                    .help(gpu ? tr("%1$@ reporting processes", String(program.gpuReportingProcesses)) : "")
                    .frame(width: 64, alignment: .trailing)
                stopButton(program.quittable ? ComputeStopTarget(program) : nil, visible: hovered == program.id || previewHovered)
            }
            .contentShape(Rectangle())
            .onTapGesture { toggle(program.id) }
            .onHover { inside in if inside { hovered = program.id } else if hovered == program.id { hovered = nil } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            // The tap gesture alone is invisible to VoiceOver and other assistive tools: give the
            // combined row the same toggle as its primary action.
            .accessibilityAction { toggle(program.id) }
            .accessibilityValue(open ? tr("Expanded") : tr("Collapsed"))
            .contextMenu {
                if program.quittable { Button(program.app != nil ? tr("Quit %1$@…", program.name) : tr("End %1$@…", program.name)) { stopping = ComputeStopTarget(program) } }
                Button(tr("Copy PIDs")) { copy(program.processes.map { String($0.pid) }.joined(separator: " ")) }
            }
            if open {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    if !program.quittable {
                        Label(tr("System processes, AI agent sessions and Thermo itself cannot be stopped here."), systemImage: "lock")
                            .font(Theme.caption).foregroundStyle(Theme.textTertiary).padding(.bottom, 2)
                    }
                    let sortedProcesses = program.processes.sorted { ((gpu ? $0.gpu : $0.cpu) ?? -1) > ((gpu ? $1.gpu : $1.cpu) ?? -1) }
                    let shown = allProcesses.contains(program.id) || sortedProcesses.count <= 10 ? sortedProcesses : Array(sortedProcesses.prefix(8))
                    ForEach(shown) { process in
                        let key = program.id + "#" + String(process.pid)
                        HStack(spacing: Theme.Space.m) {
                            // Verbatim: a PID is an identifier, not a quantity, so no thousands separator.
                            Text(verbatim: "PID \(process.pid) · \(process.label)").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                                .lineLimit(1).textSelection(.enabled).layoutPriority(1)
                            if let folder = process.folder, !program.contexts.isEmpty || program.processes.count > 1 {
                                Text(folder).font(Theme.mono).foregroundStyle(Theme.textTertiary)
                                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            }
                            Spacer(minLength: Theme.Space.s)
                            if showsPower { Text(Self.power(process.watts)).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary) }
                            Text(processPercent(gpu ? process.gpu : process.cpu)).font(Theme.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                            stopButton(program.processes.count > 1 && process.quittable == true ? ComputeStopTarget(process, in: program) : nil,
                                       visible: hovered == key || previewHovered, small: true)
                        }
                        .frame(minHeight: 20)
                        .contentShape(Rectangle())
                        .onHover { inside in if inside { hovered = key } else if hovered == key { hovered = nil } }
                        .contextMenu {
                            if process.quittable == true { Button(tr("End %1$@…", process.label)) { stopping = ComputeStopTarget(process, in: program) } }
                            Button(tr("Copy PID")) { copy(String(process.pid)) }
                        }
                    }

                    if shown.count < sortedProcesses.count {
                        Button(tr("Show the other %1$@", String(sortedProcesses.count - shown.count))) {
                            withAnimation(Theme.standard.unlessReduced(reduceMotion)) { _ = allProcesses.insert(program.id) }
                        }
                        .buttonStyle(.borderless).font(Theme.caption.weight(.medium)).foregroundStyle(Theme.accent)
                    }
                    // Folders already shown beside their processes are not listed again.
                    ForEach(Array(Set(program.contexts).subtracting(program.processes.compactMap(\.folder))).sorted(), id: \.self) { context in
                        Text(context).font(Theme.mono).foregroundStyle(Theme.textTertiary).textSelection(.enabled)
                    }
                }
                .padding(.leading, 36).padding(.trailing, Theme.Space.xs)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
        .hoverHighlight()
    }


    /// Fixed width either way, so percentages stay aligned whether or not a row can be stopped.
    func stopButton(_ target: ComputeStopTarget?, visible: Bool, small: Bool = false) -> some View {
        Group {
            if let target {
                Button(target.app != nil ? tr("Quit") : tr("End")) { stopping = target }
                    .buttonStyle(.borderless).font((small ? Theme.caption : Theme.secondary).weight(.medium))
                    .foregroundStyle(target.app != nil ? Theme.accent : Theme.danger)
                    .opacity(visible ? 1 : 0).allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
            } else { Color.clear }
        }
        .frame(width: 40, alignment: .trailing)
    }

    /// `--expand-rows N` (offscreen snapshots only): open the first N multi-process programs and show the
    /// first one's stop buttons as if hovered. Computed, because snapshots render without lifecycle events.
    private func snapshotOpen(in programs: [ComputeProgram]) -> [String] {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--expand-rows"), i + 1 < args.count, let n = Int(args[i + 1]), n > 0 else { return [] }
        return programs.filter { $0.processes.count > 1 }.prefix(n).map(\.id)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Re-checks each process is the one that was read (same PID, owner and start time) before signalling it.
    func stop(_ target: ComputeStopTarget) {
        guard available() else { stopProblem = tr("This feature is switched off."); return }
        stopProblem = nil
        if let path = target.app {
            guard let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleURL?.standardizedFileURL.path == path && target.pids.contains($0.processIdentifier)
            }) else { stopProblem = tr("%1$@ changed or exited since the reading. Check again before stopping it.", target.name); return }
            let outcome=ProcessActionGate.attempt(target.identities.first{$0.pid==app.processIdentifier},allowApplication:true){_ in app.terminate()}
            guard outcome == .requested || outcome == .declined else {
                stopProblem=tr("System processes, AI agent sessions and Thermo itself cannot be stopped here.");return
            }
            let accepted=outcome == .requested
            if accepted && !gpu && baseline == nil { baseline = model.current }
            if !accepted { stopProblem = tr("%1$@ did not accept the quit request. Check its dialogs.", target.name) }
            Self.record(action: "quit", target: target, items: [(target.name, accepted)])
            return
        }
        var skipped = false
        var items: [(String, Bool)] = []
        for (pid, _) in target.processes {
            let outcome=ProcessActionGate.attempt(target.identities.first{$0.pid==pid},allowApplication:false){value in kill(value.pid,SIGTERM)==0}
            guard outcome == .requested || outcome == .declined else {skipped=true;continue}
            let sent=outcome == .requested
            if !sent {skipped=true}
            items.append(("\(target.name) · PID \(pid)",sent))
        }
        if skipped { stopProblem = tr("%1$@ changed or exited since the reading. Check again before stopping it.", target.name) }
        if !gpu && baseline == nil && items.contains(where: { $0.1 }) { baseline = model.current }
        if !items.isEmpty { Self.record(action: "end", target: target, items: items) }
    }

    /// Stops started here go into the same History list as those from the Memory page and the slowdown card.
    static func record(action: String, target: ComputeStopTarget, items: [(String, Bool)]) {
        OperationJournal.record(OperationRecord(feature: "pulse", action: action, subject: target.name,
                                                items: items.map { .init(target: $0.0, status: $0.1 ? "done" : "failed",
                                                                         detail: $0.1 ? "requested" : "notDelivered") }))
    }
}

enum ComputeSort: String, CaseIterable, Identifiable {
    case usage, power, name, processes
    var id: String { rawValue }
    var title: String {
        switch self {
        case .usage: tr("Usage")
        case .power: tr("Power")
        case .name: tr("Name")
        case .processes: tr("Processes")
        }
    }
}

/// What a Quit/End confirmation is about: a whole program or one of its processes.
struct ComputeStopTarget: Identifiable {
    let id: String
    let name: String
    let app: String?
    let processes: [(pid: pid_t, started: Date?)]
    let identities:[ProcessIdentity]
    var pids: [pid_t] { processes.map(\.pid) }
    init(_ program: ComputeProgram) {
        id = program.id; name = program.name; app = program.app
        processes = program.processes.map { ($0.pid, $0.started) }
        identities = program.processes.compactMap(\.identity)
    }
    init(_ process: ComputeProcess, in program: ComputeProgram) {
        id = program.id + "#" + String(process.pid); name = process.label; app = nil
        processes = [(process.pid, process.started)]
        identities = process.identity.map{[$0]} ?? []
    }
    var title: String { app != nil ? tr("Quit %1$@?", name) : tr("End %1$@?", name) }
    var summary: String {
        app != nil ? tr("The app is asked to quit, the same as ⌘Q; it can save your work first.")
                   : tr("The process is asked to stop (SIGTERM). Unsaved work in it may be lost.")
    }
    var lines: [String] { app != nil ? [tr("quit %1$@", app!)] : pids.map { "kill -TERM \($0)" } }
}
